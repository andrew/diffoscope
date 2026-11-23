# frozen_string_literal: true

require "open3"
require "json"
require "tempfile"

module Diffoscope
  class Runner
    NAME = "diffoscope"

    attr_reader :path1, :path2, :options

    def initialize(path1, path2, options = {})
      @path1 = path1
      @path2 = path2
      @options = options
    end

    def run
      stdout, stderr, status = Open3.capture3(*build_command)

      if stdout.empty? && status.success?
        Result.new({}, source1: path1, source2: path2)
      else
        begin
          data = JSON.parse(stdout)
          Result.new(data, source1: path1, source2: path2)
        rescue JSON::ParserError => e
          raise ExecutionError, "Failed to parse diffoscope output: #{e.message}\nStderr: #{stderr}"
        end
      end
    end

    def build_command
      cmd = [executable!, path1, path2, "--json", "-"]
      cmd += ["--new-file"] if options[:new_file]
      cmd += ["--max-diff-block-lines", options[:max_diff_block_lines].to_s] if options[:max_diff_block_lines]
      cmd
    end

    def executable!
      self.class.executable ||
        raise(NotInstalledError, "diffoscope is not installed. See https://diffoscope.org for installation options.")
    end

    # This gem installs an executable with the same name, often earlier on
    # PATH than the real one, so Ruby scripts and version manager shims for
    # them are skipped.
    def self.executable
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        next if dir.empty?
        candidate = File.join(dir, NAME)
        next unless File.file?(candidate) && File.executable?(candidate)
        return candidate unless ruby_wrapper?(candidate)
      end
      nil
    end

    def self.ruby_wrapper?(path)
      head = File.open(path, "rb") { |file| file.read(1024) }.to_s
      head.match?(/\A#!.*ruby/) || (head.start_with?("#!") && head.match?(/(rbenv|asdf)"? exec/))
    rescue SystemCallError
      false
    end

    def self.installed?
      !executable.nil?
    end
  end
end
