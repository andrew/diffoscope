# frozen_string_literal: true

require "test_helper"

class TestResolver < Minitest::Test
  def setup
    Diffoscope::Resolver.any_instance.stubs(:resolve_host).returns(["93.184.216.34"])
  end

  def test_input_type_file
    File.stubs(:exist?).with("/path/to/file.txt").returns(true)
    resolver = Diffoscope::Resolver.new("/path/to/file.txt", temp_dir: "/tmp")
    assert_equal :file, resolver.input_type
  end

  def test_input_type_url_https
    File.stubs(:exist?).returns(false)
    resolver = Diffoscope::Resolver.new("https://example.com/file.tar.gz", temp_dir: "/tmp")
    assert_equal :url, resolver.input_type
  end

  def test_input_type_url_http
    File.stubs(:exist?).returns(false)
    resolver = Diffoscope::Resolver.new("http://example.com/file.tar.gz", temp_dir: "/tmp")
    assert_equal :url, resolver.input_type
  end

  def test_input_type_purl
    File.stubs(:exist?).returns(false)
    resolver = Diffoscope::Resolver.new("pkg:gem/rails@7.0.0", temp_dir: "/tmp")
    assert_equal :purl, resolver.input_type
  end

  def test_input_type_raises_for_unknown
    File.stubs(:exist?).returns(false)
    resolver = Diffoscope::Resolver.new("something-weird", temp_dir: "/tmp")
    assert_raises(ArgumentError) { resolver.input_type }
  end

  def test_input_type_refuses_existing_file_without_local_files
    Dir.mktmpdir do |dir|
      path = File.join(dir, "test.txt")
      File.write(path, "hello world")

      resolver = Diffoscope::Resolver.new(path, temp_dir: dir, local_files: false)
      error = assert_raises(Diffoscope::ResolverError) { resolver.resolve }
      assert_match "Not a URL or purl", error.message
      assert_nil resolver.sha256
    end
  end

  def test_input_type_does_not_touch_disk_without_local_files
    File.expects(:exist?).never
    resolver = Diffoscope::Resolver.new("https://example.com/file.tar.gz", temp_dir: "/tmp", local_files: false)
    assert_equal :url, resolver.input_type
  end

  def test_resolve_file_returns_path_and_sets_sha256
    Dir.mktmpdir do |dir|
      path = File.join(dir, "test.txt")
      File.write(path, "hello world")

      resolver = Diffoscope::Resolver.new(path, temp_dir: dir)
      result = resolver.resolve

      assert_equal path, result
      assert_equal Digest::SHA256.hexdigest("hello world"), resolver.sha256
    end
  end

  def test_resolve_url_downloads_file
    stub_request(:get, "https://example.com/file.txt")
      .to_return(status: 200, body: "content here")

    Dir.mktmpdir do |dir|
      resolver = Diffoscope::Resolver.new("https://example.com/file.txt", temp_dir: dir)
      path = resolver.resolve

      assert File.exist?(path)
      assert_equal "content here", File.read(path)
      assert_equal Digest::SHA256.hexdigest("content here"), resolver.sha256
    end
  end

  def test_resolve_url_raises_on_non_200
    stub_request(:get, "https://example.com/missing.txt")
      .to_return(status: 404)

    Dir.mktmpdir do |dir|
      resolver = Diffoscope::Resolver.new("https://example.com/missing.txt", temp_dir: dir)
      assert_raises(Diffoscope::DownloadError) { resolver.resolve }
    end
  end

  def test_refuses_loopback_private_and_metadata_addresses
    %w[
      http://127.0.0.1/a.tgz http://10.0.0.5/a.tgz http://192.168.1.1/a.tgz http://169.254.169.254/latest
      http://[::1]/a.tgz http://[::ffff:127.0.0.1]/a.tgz http://[fe80::1]/a.tgz http://0.0.0.0/a.tgz
    ].each do |url|
      error = assert_raises(Diffoscope::DownloadError, url) { download(url) }
      assert_match "Address not allowed", error.message, url
    end
    assert_not_requested :get, /.*/
  end

  def test_refuses_hostname_resolving_to_private_address
    Diffoscope::Resolver.any_instance.stubs(:resolve_host).returns(["93.184.216.34", "192.168.1.1"])
    error = assert_raises(Diffoscope::DownloadError) { download("https://rebind.example/a.tgz") }
    assert_match "Address not allowed", error.message
    assert_not_requested :get, /.*/
  end

  def test_refuses_hostname_that_does_not_resolve
    Diffoscope::Resolver.any_instance.stubs(:resolve_host).returns([])
    error = assert_raises(Diffoscope::DownloadError) { download("https://nowhere.example/a.tgz") }
    assert_match "Could not resolve", error.message
  end

  def test_pins_the_checked_addresses
    Diffoscope::Resolver.any_instance.stubs(:resolve_host).returns(["93.184.216.34", "2606:2800:220:1::1"])
    resolver = Diffoscope::Resolver.new("https://example.com/file.txt", temp_dir: "/tmp")
    assert_equal ["93.184.216.34", "[2606:2800:220:1::1]"], resolver.public_addresses("example.com")
    assert_nil resolver.public_addresses("93.184.216.34")
  end

  def test_refuses_non_http_download_urls
    %w[file:///etc/passwd ftp://example.com/a.tgz gopher://example.com/ http:///a.tgz].each do |url|
      Dir.mktmpdir do |dir|
        resolver = Diffoscope::Resolver.new("pkg:generic/a@1", temp_dir: dir)
        error = assert_raises(Diffoscope::DownloadError, url) { resolver.download_to_temp(url) }
        assert_match "only http and https", error.message, url
      end
    end
  end

  def test_refuses_redirect_to_private_address
    stub_request(:get, "https://example.com/file.txt")
      .to_return(status: 302, headers: { "Location" => "http://169.254.169.254/latest/meta-data" })

    error = assert_raises(Diffoscope::DownloadError) { download("https://example.com/file.txt") }
    assert_match "Address not allowed", error.message
    assert_not_requested :get, /169\.254/
  end

  def test_refuses_redirect_to_non_http_url
    stub_request(:get, "https://example.com/file.txt")
      .to_return(status: 302, headers: { "Location" => "file:///etc/passwd" })

    error = assert_raises(Diffoscope::DownloadError) { download("https://example.com/file.txt") }
    assert_match "only http and https", error.message
  end

  def test_follows_redirect_to_public_address
    stub_request(:get, "https://example.com/file.txt")
      .to_return(status: 302, body: "moved", headers: { "Location" => "/mirror/file.txt" })
    stub_request(:get, "https://example.com/mirror/file.txt").to_return(status: 200, body: "content here")

    Dir.mktmpdir do |dir|
      resolver = Diffoscope::Resolver.new("https://example.com/file.txt", temp_dir: dir)
      path = resolver.resolve
      assert_equal "content here", File.read(path)
      assert_equal Digest::SHA256.hexdigest("content here"), resolver.sha256
    end
  end

  def test_stops_after_too_many_redirects
    stub_request(:get, "https://example.com/file.txt")
      .to_return(status: 302, headers: { "Location" => "https://example.com/file.txt" })

    error = assert_raises(Diffoscope::DownloadError) { download("https://example.com/file.txt") }
    assert_match "too many redirects", error.message
    assert_requested :get, "https://example.com/file.txt", times: Diffoscope::Resolver::MAX_REDIRECTS + 1
  end

  def test_refuses_downloads_over_the_size_limit
    stub_request(:get, "https://example.com/file.txt").to_return(status: 200, body: "a" * 2048)

    error = assert_raises(Diffoscope::DownloadError) { download("https://example.com/file.txt", max_download_size: 1024) }
    assert_match "larger than 1024 bytes", error.message
  end

  def test_raises_when_download_times_out
    stub_request(:get, "https://example.com/file.txt").to_timeout

    error = assert_raises(Diffoscope::DownloadError) { download("https://example.com/file.txt") }
    assert_match "timed out", error.message
  end

  def test_redirects_share_one_deadline
    stub_request(:get, "https://example.com/file.txt")
      .to_return(status: 302, headers: { "Location" => "https://example.com/file.txt" })

    error = assert_raises(Diffoscope::DownloadError) { download("https://example.com/file.txt", download_timeout: 0) }
    assert_match "timed out", error.message
    assert_not_requested :get, /.*/
  end

  def test_compare_keeps_downloads_with_the_same_filename_apart
    stub_request(:get, "https://a.example/pkg.tgz").to_return(status: 200, body: "first")
    stub_request(:get, "https://b.example/pkg.tgz").to_return(status: 200, body: "second")

    contents = nil
    runner = stub(run: Diffoscope::Result.new({}))
    Diffoscope::Runner.expects(:new).with { |path1, path2, _| contents = [File.read(path1), File.read(path2)] }.returns(runner)

    Diffoscope.compare("https://a.example/pkg.tgz", "https://b.example/pkg.tgz")
    assert_equal %w[first second], contents
  end

  def test_compare_refuses_local_files_when_disabled
    Diffoscope::Runner.expects(:new).never
    Dir.mktmpdir do |dir|
      path = File.join(dir, "secret.txt")
      File.write(path, "secret")
      assert_raises(Diffoscope::ResolverError) do
        Diffoscope.compare(path, "https://example.com/file.txt", local_files: false)
      end
    end
    assert_not_requested :get, /.*/
  end

  def test_compare_passes_only_runner_options_to_runner
    stub_request(:get, "https://example.com/a.txt").to_return(status: 200, body: "a")
    stub_request(:get, "https://example.com/b.txt").to_return(status: 200, body: "b")
    runner = stub(run: Diffoscope::Result.new({}))
    Diffoscope::Runner.expects(:new).with(anything, anything, { new_file: true }).returns(runner)

    result = Diffoscope.compare("https://example.com/a.txt", "https://example.com/b.txt", new_file: true, local_files: false)
    assert_equal Digest::SHA256.hexdigest("a"), result.sha256_1
    assert_equal Digest::SHA256.hexdigest("b"), result.sha256_2
  end

  def download(url, **options)
    Dir.mktmpdir do |dir|
      Diffoscope::Resolver.new(url, temp_dir: dir, **options).resolve
    end
  end
end
