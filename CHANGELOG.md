## [Unreleased]

- Add `local_files: false` option to `Diffoscope.compare` to accept only URLs and purls
- Downloads refuse non-http(s) URLs and loopback, private, link-local and metadata addresses, including on redirects
- Add `max_download_size` option, 250 MB by default
- Add `download_timeout` option, 60 seconds by default
- Find the real `diffoscope` binary when this gem's executable is earlier on `PATH`
- Fix two downloads with the same filename overwriting each other
- Fix diffs of two plain files being reported as identical

## [0.1.0] - 2026-01-02

- Initial release
