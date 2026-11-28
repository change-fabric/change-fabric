# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "socket"
require "open3"
require "fileutils"
require_relative "../scripts/change_config"
require_relative "../scripts/change_docker"
require_relative "../scripts/change_lane_testcases"

# The testcases lane in `mode: playwright`, for real: host Node runs a small
# fixture project's own Playwright, and its browser is the pinned browserless
# container reached with `chromium.connectOverCDP`. The page under test is a
# host server the container reaches through the same host.docker.internal
# route the browserless lane uses, so a spec that loads it can only have run
# in the container. Skips without Docker or without a way to install
# @playwright/test.
class ChangeLaneTestcasesPlaywrightDockerTest < Minitest::Test
  PLAYWRIGHT_VERSION = "1.65.1"
  Ctx = Struct.new(:network, :target_url, :browserless, :evidence_dir, :run_id, :commit)

  CONFIG = <<~JS
    import { defineConfig } from '@playwright/test'
    export default defineConfig({
      testDir: './e2e',
      retries: 0,
      reporter: 'list',
      use: { baseURL: process.env.CF_BASE_URL },
      projects: [{ name: 'chromium', use: { browserName: 'chromium' } }],
    })
  JS

  # The reference doc's fixture override, verbatim in effect.
  SUPPORT = <<~JS
    import { test as base, chromium } from '@playwright/test'
    export const test = base.extend({
      browser: [async ({}, use) => {
        const ws = process.env.CF_BROWSER_WS
        const browser = ws ? await chromium.connectOverCDP(ws) : await chromium.launch()
        await use(browser)
        await browser.close()
      }, { scope: 'worker' }],
    })
    export { expect } from '@playwright/test'
  JS

  HEADING_SPEC = <<~JS
    import { test, expect } from '../support/test.js'
    test('the heading renders', async ({ page }) => {
      await page.goto('/')
      await expect(page.locator('h1')).toHaveText('Fixture app')
    })
  JS

  TITLE_SPEC = <<~JS
    import { test, expect } from '../support/test.js'
    test('the document is titled', async ({ page }) => {
      await page.goto('/')
      await expect(page).toHaveTitle('Fixture')
    })
  JS

  FAILING_SPEC = <<~JS
    import { test, expect } from '../support/test.js'
    test('expects a heading that is not there', async ({ page }) => {
      await page.goto('/')
      await expect(page.locator('h2')).toHaveText('Nope', { timeout: 1500 })
    })
  JS

  def setup
    skip "docker not available" unless ChangeDocker.available?
    @modules = install_playwright
    skip "could not install @playwright/test #{PLAYWRIGHT_VERSION}" unless @modules
    @server = TCPServer.new("0.0.0.0", 0)
    @port = @server.addr[1]
    @thread = Thread.new { serve }
  end

  def teardown
    @thread&.kill
    @server&.close
  end

  # One cached install shared by every run of this test on the machine. The
  # package only: Playwright's own browsers are never downloaded, because the
  # browser is the container's.
  def install_playwright
    dir = File.join(Dir.tmpdir, "cf-playwright-fixture-#{PLAYWRIGHT_VERSION}")
    modules = File.join(dir, "node_modules")
    return modules if File.file?(File.join(modules, "@playwright", "test", "package.json"))

    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "package.json"), JSON.generate("name" => "cf-playwright-fixture", "private" => true))
    _out, status = Open3.capture2e("npm", "install", "--no-audit", "--no-fund", "--ignore-scripts",
                                   "@playwright/test@#{PLAYWRIGHT_VERSION}", chdir: dir)
    status.success? ? modules : nil
  rescue SystemCallError
    nil
  end

  def serve
    body = "<!doctype html><title>Fixture</title><h1>Fixture app</h1>"
    loop do
      client = @server.accept
      Thread.new(client) do |socket|
        socket.gets
        while (line = socket.gets) && line != "\r\n"; end
        socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        socket.close
      end
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def project(dir, specs, config: CONFIG)
    FileUtils.mkdir_p([ File.join(dir, "e2e"), File.join(dir, "support") ])
    File.write(File.join(dir, "package.json"), JSON.generate("type" => "module"))
    File.write(File.join(dir, "playwright.config.js"), config)
    File.write(File.join(dir, "support", "test.js"), SUPPORT)
    specs.each { |name, text| File.write(File.join(dir, "e2e", name), text) }
    File.symlink(@modules, File.join(dir, "node_modules"))
  end

  def run_lane(dir, extra = {})
    block = { "mode" => "playwright", "playwright" => { "config" => "playwright.config.js" },
              "trust_paths" => [ "playwright.config.js", "e2e/", "support/" ] }.merge(extra)
    config = ChangeConfig::LaneConfig.new("testcases", block, dir)
    ctx = Ctx.new(nil, "http://host.docker.internal:#{@port}", nil, nil, "docker-1", "abc123")
    ChangeLaneTestcases.new(config, ctx).run
  end

  def test_two_specs_pass_against_the_pinned_browser_over_cdp
    Dir.mktmpdir do |dir|
      project(dir, { "heading.spec.js" => HEADING_SPEC, "title.spec.js" => TITLE_SPEC })
      findings = run_lane(dir)
      assert_equal 2, findings.size, findings.map(&:detail).inspect
      assert(findings.all?(&:pass?), findings.map { |finding| [ finding.check, finding.detail ] }.inspect)
      assert_equal [ "the document is titled [chromium]", "the heading renders [chromium]" ], findings.map(&:check).sort
    end
  end

  def test_a_failing_spec_fails_the_lane
    Dir.mktmpdir do |dir|
      project(dir, { "heading.spec.js" => HEADING_SPEC, "missing.spec.js" => FAILING_SPEC })
      findings = run_lane(dir)
      failing = findings.select(&:fail?)
      assert_equal [ "expects a heading that is not there [chromium]" ], failing.map(&:check)
      assert_equal "e2e/missing.spec.js:2", failing.first.location
      assert(findings.any?(&:pass?))
    end
  end

  def test_grep_narrows_the_selection_and_an_empty_one_fails
    Dir.mktmpdir do |dir|
      tagged = HEADING_SPEC.sub("'the heading renders'", "'the heading renders @gate'")
      project(dir, { "heading.spec.js" => tagged, "title.spec.js" => TITLE_SPEC })
      narrowed = run_lane(dir, "playwright" => { "config" => "playwright.config.js", "grep" => "@gate" })
      assert_equal [ "the heading renders @gate [chromium]" ], narrowed.map(&:check)

      empty = run_lane(dir, "playwright" => { "config" => "playwright.config.js", "grep" => "@nothing" })
      assert_equal [ "empty selection" ], empty.map(&:check)
      assert(empty.all?(&:fail?))
    end
  end

  def test_a_webkit_project_is_rejected_loudly_before_any_browser_starts
    Dir.mktmpdir do |dir|
      config = CONFIG.sub("{ name: 'chromium', use: { browserName: 'chromium' } }",
                          "{ name: 'chromium', use: { browserName: 'chromium' } }, { name: 'safari', use: { browserName: 'webkit' } }")
      project(dir, { "heading.spec.js" => HEADING_SPEC }, config: config)
      findings = run_lane(dir)
      assert_equal [ "project safari" ], findings.map(&:check)
      assert findings.first.fail?
      assert_includes findings.first.detail, "webkit"
      assert_includes findings.first.detail, "never swapped"
    end
  end

  def test_specs_outside_trust_paths_are_refused_before_node_runs_them
    Dir.mktmpdir do |dir|
      project(dir, { "heading.spec.js" => HEADING_SPEC })
      findings = run_lane(dir, "trust_paths" => [ "playwright.config.js" ])
      assert_equal [ "trust_paths" ], findings.map(&:check)
      assert findings.first.fail?
    end
  end
end
