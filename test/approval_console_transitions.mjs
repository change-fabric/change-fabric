// Behaviour scenarios for the approval console page script, run as a
// browserless /function module by approval_console_transitions_test.rb, which
// prepends `globalThis.PREVIEW_URL = "..."` and asserts on the returned
// snapshots. Each scenario loads the real page (no fragment) from the preview
// renderer in a fresh page, after stubbing the passkey and the approve POST
// from outside the page: the page script has no test mode.
const LIFETIME_MS = 15 * 60 * 1000;

const SCENARIOS = {
  // state-transition table: pending, code complete
  code_complete: { type: "12a4b5678", click: false, hang: true, settle: "waiting" },
  // six digits submit on their own; a refused prompt keeps the code for a tap
  auto_not_allowed: { type: "482913", click: false, cancel: true },
  pasted_spaced: { paste: "482 913", click: false, hang: true, settle: "waiting" },
  code_incomplete: { type: "12345", click: false },
  countdown: { click: false },
  // waiting for passkey: the stubbed get never settles
  waiting: { type: "482913", click: true, hang: true, settle: "waiting" },
  // correcting a digit while the first prompt is open must not start a second one
  edit_in_flight: { type: "482913", click: false, hang: true, settle: "waiting", retype: "4" },
  wrong_code: { type: "482913", click: true, status: 401, body: { error: "totp_invalid" } },
  assertion_failure: { type: "482913", click: true, status: 401, body: { error: "assertion_invalid" } },
  lock: { type: "482913", click: true, status: 423, body: { error: "locked", locked_until: "2026-11-20T21:58:00Z" } },
  busy: { type: "482913", click: true, status: 503, body: { error: "busy" } },
  other_refusal: { type: "482913", click: true, status: 500, body: { error: "boom" } },
  expiry_server: { type: "482913", click: true, status: 410, body: { error: "expired" } },
  expiry_client: { click: false, shiftMs: LIFETIME_MS + 61000 },
  expiring_now: { click: false, shiftMs: LIFETIME_MS + 30000 },
  success: { type: "482913", click: true, status: 200, body: { proof: { kind: "stub" } } },
  approved_elsewhere: { type: "482913", click: true, status: 409, body: { error: "not_pending" } },
  replayed_code: { type: "482913", click: true, status: 409, body: { error: "replay" } },
  passkey_cancelled: { type: "482913", click: true, cancel: true },
  passkey_unsupported: { click: false, noPasskey: true },
  // in-app browser (P2): hint above the form, form unchanged
  in_app_facebook: { click: false, ua: "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 [FBAN/FBIOS;FBAV/450.0]" },
  in_app_webview: { click: false, ua: "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148" },
  safari: { click: false, ua: "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1" },
  desktop_chrome: { click: false }
};

async function snapshot(page) {
  return page.evaluate(() => {
    const $ = (id) => document.getElementById(id);
    return {
      result_hidden: $("result").hidden,
      result_kind: $("result").dataset.kind,
      result_big: $("result-big").textContent,
      result_sub: $("result-sub").textContent,
      msg: $("msg") ? $("msg").textContent : null,
      form: !!$("approve"),
      away: !!$("away"),
      countdown: $("countdown") ? $("countdown").textContent : null,
      totp_value: $("totp") ? $("totp").value : null,
      totp_disabled: $("totp") ? $("totp").disabled : null,
      go_disabled: $("go") ? $("go").disabled : null,
      go_focused: document.activeElement === $("go"),
      hint_hidden: $("inapp") ? $("inapp").hidden : null,
      hint_text: $("inapp") ? $("inapp").textContent : null,
      hint_before_form: $("inapp") ? !!($("inapp").compareDocumentPosition($("approve")) & Node.DOCUMENT_POSITION_FOLLOWING) : null,
      card_first: !!$("card") && !!($("card").compareDocumentPosition(document.querySelector(".changes")) & Node.DOCUMENT_POSITION_FOLLOWING),
      totp_in_first_viewport: $("totp") ? (() => { const r = $("totp").getBoundingClientRect(); return r.top >= 0 && r.bottom <= window.innerHeight && window.scrollY === 0; })() : null,
      fixed_or_sticky: [...document.querySelectorAll("*")].filter((el) => /fixed|sticky/.test(getComputedStyle(el).position)).length,
      what_changes: document.querySelector(".changes").textContent,
      calls: window.__calls || [],
      gets: window.__gets || 0
    };
  });
}

async function runScenario(browser, cfg) {
  const page = await browser.newPage();
  await page.setViewport({ width: 390, height: 844 });
  if (cfg.ua) await page.setUserAgent(cfg.ua);
  await page.evaluateOnNewDocument((c) => {
    window.__calls = [];
    window.__gets = 0;
    const buf = () => new ArrayBuffer(4);
    const get = async () => {
      window.__gets += 1;
      if (c.hang) return new Promise(() => {});
      if (c.cancel) throw new DOMException("cancelled", "NotAllowedError");
      return { rawId: buf(), response: { authenticatorData: buf(), clientDataJSON: buf(), signature: buf() } };
    };
    Object.defineProperty(navigator, "credentials", { value: { get }, configurable: true });
    window.fetch = async (url, opts) => {
      window.__calls.push({ url: String(url), body: opts && opts.body });
      return new Response(JSON.stringify(c.body || {}), { status: c.status || 200, headers: { "content-type": "application/json" } });
    };
    if (c.shiftMs) {
      const real = Date.now;
      Date.now = () => real() + c.shiftMs;
    }
    if (c.noPasskey) window.PublicKeyCredential = undefined;
    else if (!window.PublicKeyCredential) window.PublicKeyCredential = function () {};
  }, cfg);
  await page.goto(`${globalThis.PREVIEW_URL}/type/carve-out/state/pending`, { waitUntil: "load" });
  if (cfg.paste) {
    await page.evaluate((text) => {
      const dt = new DataTransfer();
      dt.setData("text", text);
      document.getElementById("totp").dispatchEvent(new ClipboardEvent("paste", { clipboardData: dt, bubbles: true, cancelable: true }));
    }, cfg.paste);
  }
  if (cfg.type) await page.type("#totp", cfg.type);
  const settled = () => page.waitForFunction(() => {
    const r = document.getElementById("result");
    const m = document.getElementById("msg");
    return !r.hidden || (m && m.textContent && m.textContent !== "Waiting for your passkey");
  }, { timeout: 8000 });
  const submits = (cfg.type || "").replace(/\D/g, "").length >= 6;
  if (cfg.settle === "waiting") {
    await page.waitForFunction(() => document.getElementById("msg").textContent === "Waiting for your passkey", { timeout: 8000 });
    if (cfg.retype) {
      await page.focus("#totp");
      await page.keyboard.press("Backspace");
      await page.type("#totp", cfg.retype);
    }
  } else if (submits) {
    // Six digits auto-submit; a click is a manual retry once Approve is enabled again.
    await settled();
    const enabled = await page.evaluate(() => { const g = document.getElementById("go"); return !!g && !g.disabled; });
    if (cfg.click && enabled) {
      await page.click("#go");
      await settled();
    }
  } else if (cfg.shiftMs && cfg.shiftMs > LIFETIME_MS + 60000) {
    await page.waitForFunction(() => !document.getElementById("result").hidden, { timeout: 8000 });
  }
  const shot = await snapshot(page);
  await page.close();
  return shot;
}

export default async function ({ page }) {
  const browser = page.browser();
  const out = {};
  for (const [name, cfg] of Object.entries(SCENARIOS)) {
    try {
      out[name] = await runScenario(browser, cfg);
    } catch (error) {
      out[name] = { error: String(error && error.message ? error.message : error) };
    }
  }
  return { data: out, type: "application/json" };
}
