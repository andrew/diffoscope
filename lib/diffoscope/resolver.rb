# frozen_string_literal: true

require "tempfile"
require "fileutils"
require "digest"
require "ipaddr"
require "socket"
require "uri"
require "typhoeus"
require "purl"

module Diffoscope
  class Resolver
    MAX_DOWNLOAD_SIZE = 250 * 1024 * 1024
    DOWNLOAD_TIMEOUT = 60
    MAX_REDIRECTS = 5
    REDIRECT_CODES = [301, 302, 303, 307, 308].freeze
    DENIED_RANGES = %w[
      0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
      192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4
      ::/128 ::1/128 64:ff9b::/96 fc00::/7 fe80::/10 ff00::/8
    ].map { |range| IPAddr.new(range) }.freeze

    attr_reader :input, :temp_dir, :local_files, :max_download_size, :download_timeout
    attr_accessor :sha256

    def initialize(input, temp_dir:, local_files: true, max_download_size: MAX_DOWNLOAD_SIZE, download_timeout: DOWNLOAD_TIMEOUT)
      @input = input
      @temp_dir = temp_dir
      @local_files = local_files
      @max_download_size = max_download_size
      @download_timeout = download_timeout
      @sha256 = nil
    end

    def resolve
      case input_type
      when :file
        resolve_file
      when :url
        resolve_url
      when :purl
        resolve_purl
      end
    end

    def input_type
      if local_files && File.exist?(input)
        :file
      elsif input.start_with?("pkg:")
        :purl
      elsif input.match?(%r{\Ahttps?://})
        :url
      elsif local_files
        raise ArgumentError, "Cannot determine input type for: #{input}"
      else
        raise ResolverError, "Not a URL or purl: #{input}"
      end
    end

    def resolve_file
      @sha256 = Digest::SHA256.file(input).hexdigest
      input
    end

    def resolve_url
      download_to_temp(input)
    end

    def resolve_purl
      purl = Purl.parse(input)
      download_url = purl.download_url
      raise ResolverError, "Cannot resolve download URL for: #{input}" if download_url.nil?
      download_to_temp(download_url)
    end

    def download_to_temp(url)
      # a directory per download, so two inputs with the same filename don't collide
      path = File.join(Dir.mktmpdir("input", temp_dir), download_filename(url))
      target = url
      response = nil
      # one deadline for the whole download, redirects included
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + download_timeout

      (MAX_REDIRECTS + 1).times do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise DownloadError, "Failed to download #{url}: timed out" if remaining <= 0
        response = fetch(target, path, timeout: remaining)
        raise DownloadError, "Failed to download #{url}: timed out" if response.timed_out?
        break unless REDIRECT_CODES.include?(response.code)
        location = Array(response.headers && response.headers["Location"]).last
        raise DownloadError, "Failed to download #{url}: redirect without a location" if location.nil? || location.empty?
        target = URI.join(target, location).to_s
      end

      raise DownloadError, "Failed to download #{url}: too many redirects" if REDIRECT_CODES.include?(response.code)
      raise DownloadError, "Failed to download #{url}: #{response.return_message}" if response.code.zero?
      raise DownloadError, "Failed to download #{url}: HTTP #{response.code}" if response.code != 200

      @sha256 = Digest::SHA256.file(path).hexdigest
      path
    rescue URI::InvalidURIError
      raise DownloadError, "Failed to download #{url}: invalid URL"
    end

    def download_filename(url)
      filename = File.basename(URI.parse(url).path.to_s)
      ["", ".", ".."].include?(filename) ? "download" : filename
    end

    # Redirects are followed by the caller so every hop gets the same checks.
    def fetch(target, path, timeout: download_timeout)
      uri = URI.parse(target)
      unless uri.is_a?(URI::HTTP) && uri.hostname && !uri.hostname.empty?
        raise DownloadError, "Failed to download #{target}: only http and https URLs are supported"
      end

      options = { followlocation: false, timeout_ms: (timeout * 1000).ceil }
      pinned = public_addresses(uri.hostname)
      # pin the checked addresses so curl cannot re-resolve to a different one
      resolve_list = Ethon::Curl.slist_append(nil, "#{uri.hostname}:#{uri.port}:#{pinned.join(",")}") if pinned
      options[:resolve] = resolve_list if resolve_list

      size = 0
      response = File.open(path, "wb") do |file|
        request = Typhoeus::Request.new(uri.to_s, options)
        request.on_body do |chunk, streamed|
          next unless streamed.code == 200
          size += chunk.bytesize
          next :abort if size > max_download_size
          file.write(chunk)
        end
        request.run
      end

      raise DownloadError, "Failed to download #{target}: larger than #{max_download_size} bytes" if size > max_download_size
      response
    ensure
      Ethon::Curl.slist_free_all(resolve_list) if resolve_list
    end

    # Returns the addresses to pin for a hostname, nil for an IP literal.
    def public_addresses(host)
      literal = begin
        IPAddr.new(host)
      rescue IPAddr::InvalidAddressError
        nil
      end

      addresses = literal ? [literal.to_s] : resolve_host(host)
      raise DownloadError, "Could not resolve #{host}" if addresses.empty?
      raise DownloadError, "Address not allowed for #{host}" if addresses.any? { |address| denied_address?(address) }

      return nil if literal
      addresses.map { |address| address.include?(":") ? "[#{address}]" : address }
    end

    def resolve_host(host)
      Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
    rescue SocketError
      []
    end

    def denied_address?(address)
      ip = IPAddr.new(address.split("%").first)
      ip = ip.native if ip.ipv4_mapped?
      DENIED_RANGES.any? { |range| range.include?(ip) }
    end
  end
end
