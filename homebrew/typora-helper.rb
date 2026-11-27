class TyporaHelper < Formula
  desc "Local filesystem helper for typora-community-plugin (macOS)"
  homepage "https://github.com/typora-community-plugin/typora-macos-helper"
  license "MIT"

  # A single source URL cannot differ per architecture, and `url`/`sha256` are
  # not allowed inside `on_arm`/`on_intel` (brew audit rejects it), so pick the
  # slice at formula load time. The version is scanned from the URL.
  if Hardware::CPU.arm?
    url "https://github.com/typora-community-plugin/typora-macos-helper/releases/download/v{{VERSION}}/typora-helper-{{VERSION}}-darwin-arm64.tar.gz"
    sha256 "{{SHA256_ARM64}}"
  else
    url "https://github.com/typora-community-plugin/typora-macos-helper/releases/download/v{{VERSION}}/typora-helper-{{VERSION}}-darwin-x64.tar.gz"
    sha256 "{{SHA256_X64}}"
  end

  depends_on macos: :ventura

  def install
    bin.install "typora-helper"
  end

  # Optional zero-prompt mode: `brew services start typora-helper`.
  # The Typora plugin then never spawns the helper itself, so Typora shows no
  # approval dialog at all. Without this, the helper is started on demand and
  # Typora asks once per launch.
  service do
    run [
      opt_bin/"typora-helper", "serve",
      "--data-dir", "#{Dir.home}/Library/Application Support/abnerworks.Typora/plugins/_helper",
      "--idle-timeout", "0"
    ]
    process_type :background
    keep_alive false
  end

  test do
    assert_match "protocol", shell_output("#{bin}/typora-helper --version")
  end
end
