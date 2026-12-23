# frozen_string_literal: true

require "minitest/autorun"
require_relative "require_docker"
require "json"
require "socket"
require_relative "../scripts/change_docker"
require_relative "../scripts/change_flow_compiler"

# The event-wait contract in a real browser: a button whose click gets its
# response back at once still satisfies the wait_for_response after it,
# because the listener is armed before the click runs. Requests are answered
# by interception, so the fixture needs no server and no network.
class ChangeFlowWaitsDockerTest < Minitest::Test
  PAGE = <<~HTML
    <!doctype html><html><body>
    <button id="save" onclick="fetch('/api/save', { method: 'POST' }).then(() => { document.getElementById('spinner').remove(); document.body.append('Saved'); })">Save</button>
    <div id="spinner">working</div>
    </body></html>
  HTML

  def setup
    require_docker!
  end

  def run_steps(steps)
    compiled = ChangeFlowCompiler.new(steps, base_url: "https://fixture.test").compile
    code = <<~JS
      #{ChangeFlowCompiler.flow_runtime_js}
      export default async ({ page }) => {
        await page.setRequestInterception(true);
        page.on("request", (request) => {
          if (request.url().endsWith("/api/save")) {
            return request.respond({ status: 201, contentType: "application/json", body: "{}" });
          }
          return request.respond({ status: 200, contentType: "text/html", body: #{JSON.generate(PAGE)} });
        });
        const steps = await cfRunFlow(page, #{JSON.generate(compiled)});
        return { data: { steps: steps.map((s) => ({ ok: s.ok, error: s.error, label: s.label })) }, type: "application/json" };
      };
    JS
    ChangeDocker.with_browserless(network: nil) { |session| session.run_function(code) }
  end

  # An inbox API sends no CORS headers, so a fetch() from the page never
  # reaches it. An error page is not a code even when it has digits in it, and
  # reading must leave the login page as it was.
  def test_a_code_source_on_another_origin_is_read
    inbox = TCPServer.new("0.0.0.0", 0)
    server = Thread.new do
      replies = [ [ "404 Not Found", "error 999999" ] ].each
      loop do
        client = inbox.accept
        nil until [ nil, "\r\n" ].include?(client.gets)
        status, body = begin
          replies.next
        rescue StopIteration
          [ "200 OK", '{"text":"Your code is 123456"}' ]
        end
        client.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        client.close
      end
    end
    source = { url: "http://host.docker.internal:#{inbox.addr[1]}/latest", pattern: '(\d{6})', timeoutMs: 8000, pollIntervalMs: 200 }
    code = <<~JS
      #{ChangeFlowCompiler.auth_runtime_js}
      export default async ({ page }) => {
        await page.setContent("<input id=code>");
        const open = () => page.browser().targets().filter((target) => target.type() === "page").length;
        const before = open();
        await fillField({ page: page }, { selector: "#code", codeSource: #{JSON.generate(source)} }, 5000);
        return { data: { typed: await page.$eval("#code", (el) => el.value), leftOpen: open() - before }, type: "application/json" };
      };
    JS
    result = ChangeDocker.with_browserless(network: nil) { |session| session.run_function(code) }
    assert_equal "123456", result["typed"]
    assert_equal 0, result["leftOpen"]
  ensure
    server&.kill
    inbox&.close
  end

  def test_an_immediate_response_still_matches_the_wait_after_its_trigger
    result = run_steps([ { "goto" => "/" }, { "click" => "#save" },
                         { "wait_for_response" => { "url" => "/api/save", "status" => 201 } },
                         { "wait_until_hidden" => "#spinner" }, { "wait_for_text" => "Saved" },
                         { "wait_for_url" => "/" } ])
    assert(result["steps"].all? { |step| step["ok"] }, result["steps"].inspect)
  end
end
