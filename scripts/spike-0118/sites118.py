#!/usr/bin/env python3
"""Spike linux-hello#118: drive one installed browser through a real relying party's own page.

   sites118.py BROWSER SITE USERNAME [ATTACHMENT]
   BROWSER: chrome | chromium-snap | chromium-flatpak | firefox-snap
   SITE:    webauthn.io | webauthn.me | yubico
   ATTACHMENT (webauthn.io only): all (default) | platform | cross-platform

Runs as the test user on DISPLAY :99. Starts the browser with a fresh profile, asks the page whether a
platform authenticator is available, registers a passkey with USERNAME, then signs in with it. Prints one
line per step: STEP <name> <OK|ERR|TIMEOUT> <detail>. The virtual authenticator, the Agent stub and the
simulated person run beside it (remote-0118.sh). Chrome-family browsers are driven over the DevTools port
with Playwright's connect_over_cdp; Firefox through Selenium and the geckodriver the Firefox snap ships.
"""
import json, os, shutil, subprocess, sys, time

BROWSERS = ("chrome", "chromium-snap", "chromium-flatpak", "firefox-snap")
SITE_NAMES = ("webauthn.io", "webauthn.me", "yubico")
ATTACHMENTS = ("all", "platform", "cross-platform")
if len(sys.argv) < 4 or sys.argv[1] not in BROWSERS or sys.argv[2] not in SITE_NAMES \
        or (len(sys.argv) > 4 and sys.argv[4] not in ATTACHMENTS):
    sys.exit(f"usage: sites118.py {{{'|'.join(BROWSERS)}}} {{{'|'.join(SITE_NAMES)}}} USER [{'|'.join(ATTACHMENTS)}]")
BROWSER, SITE, USER = sys.argv[1], sys.argv[2], sys.argv[3]
ATTACH = sys.argv[4] if len(sys.argv) > 4 else "all"
HOME = os.environ.get("HOME", "/home/lh")
# Screenshots and browser logs go to a directory only this user can open, not to fixed names in /tmp.
OUT = os.path.join(HOME, "s118", "out")
os.makedirs(OUT, mode=0o700, exist_ok=True)
PORT = 9222
WAIT = 40
UVPAA = """const r = {};
try { r.uvpaa = await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable(); } catch (e) { r.uvpaa = 'error ' + e.name; }
try { r.cma = PublicKeyCredential.isConditionalMediationAvailable ? await PublicKeyCredential.isConditionalMediationAvailable() : 'absent'; } catch (e) { r.cma = 'error ' + e.name; }
try { r.caps = PublicKeyCredential.getClientCapabilities ? await PublicKeyCredential.getClientCapabilities() : 'absent'; } catch (e) { r.caps = 'error ' + e.name; }
return JSON.stringify(r);"""


def say(step, result, detail=""):
    print(f"STEP {step} {result} {' '.join(str(detail).split())[:300]}", flush=True)


def screenshot(name):
    subprocess.run(["import", "-display", ":99", "-window", "root", os.path.join(OUT, f"{BROWSER}-{SITE}-{name}.png")],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


# ---------------------------------------------------------------- one interface over both drivers
class Cdp:
    def __init__(self):
        from playwright.sync_api import sync_playwright
        fresh = {"chrome": f"{HOME}/s118/chrome",
                 "chromium-snap": f"{HOME}/snap/chromium/common/s118",
                 "chromium-flatpak": f"{HOME}/.var/app/org.chromium.Chromium/s118"}[BROWSER]
        shutil.rmtree(fresh, ignore_errors=True); os.makedirs(fresh, exist_ok=True)
        flags = [f"--user-data-dir={fresh}", f"--remote-debugging-port={PORT}", "--no-first-run",
                 "--no-default-browser-check", "--password-store=basic", "about:blank"]
        cmd = {"chrome": ["/opt/google/chrome/chrome", "--no-sandbox"],
               "chromium-snap": ["/snap/bin/chromium"],
               "chromium-flatpak": ["flatpak", "run", "org.chromium.Chromium"]}[BROWSER] + flags
        self.proc = subprocess.Popen(cmd, stdout=open(os.path.join(OUT, f"{BROWSER}.log"), "w"), stderr=subprocess.STDOUT,
                                     start_new_session=True)
        self.pw = sync_playwright().start()
        for _ in range(60):
            try:
                self.b = self.pw.chromium.connect_over_cdp(f"http://127.0.0.1:{PORT}"); break
            except Exception:
                time.sleep(0.5)
        else:
            raise RuntimeError("no DevTools port")
        ctx = self.b.contexts[0]
        self.p = ctx.pages[0] if ctx.pages else ctx.new_page()
        self.version = self.b.version

    def goto(self, url): self.p.goto(url, wait_until="domcontentloaded", timeout=60000); time.sleep(2)
    def js(self, body): return self.p.evaluate("async () => {" + body + "}")
    def fill(self, css, text): self.p.fill(css, text, timeout=15000)
    def click(self, css): self.p.click(css, timeout=15000, no_wait_after=True)
    def select(self, css, value): self.p.select_option(css, value, timeout=15000)
    def text(self): return self.p.evaluate("() => document.body.innerText")
    def url(self): return self.p.url

    def close(self):
        try: self.b.close()
        except Exception: pass
        self.pw.stop()
        os.killpg(self.proc.pid, 15)


class Gecko:
    def __init__(self):
        from selenium import webdriver
        from selenium.webdriver.firefox.service import Service
        prof = f"{HOME}/snap/firefox/common/s118"
        shutil.rmtree(prof, ignore_errors=True); os.makedirs(prof, exist_ok=True)
        o = webdriver.FirefoxOptions()
        o.binary_location = "/snap/firefox/current/usr/lib/firefox/firefox"
        o.add_argument("-profile"); o.add_argument(prof)
        self.d = webdriver.Firefox(options=o, service=Service(executable_path="/snap/bin/geckodriver",
                                                              log_output=os.path.join(OUT, f"{BROWSER}.log")))
        self.d.set_script_timeout(30)
        self.version = "Firefox " + self.d.capabilities.get("browserVersion", "?")

    def goto(self, url): self.d.get(url); time.sleep(2)
    def js(self, body):
        return self.d.execute_async_script("const done = arguments[arguments.length - 1]; (async () => {" + body + "})().then(done, e => done('error ' + e));")
    def _el(self, css):
        from selenium.webdriver.common.by import By
        from selenium.webdriver.support.ui import WebDriverWait
        from selenium.webdriver.support import expected_conditions as EC
        return WebDriverWait(self.d, 15).until(EC.element_to_be_clickable((By.CSS_SELECTOR, css)))
    def fill(self, css, text): e = self._el(css); e.clear(); e.send_keys(text)
    def click(self, css): self._el(css).click()
    def select(self, css, value):
        from selenium.webdriver.support.ui import Select
        Select(self._el(css)).select_by_value(value)
    def text(self): return self.d.execute_script("return document.body.innerText")
    def url(self): return self.d.current_url
    def close(self):
        try: self.d.quit()
        except Exception: pass


def wait_for(drv, ok, bad, name):
    """Poll the page text until one of the ok or bad phrases shows; report the step."""
    t0 = time.monotonic()
    while time.monotonic() - t0 < WAIT:
        try: t = drv.text()
        except Exception as e: t = f"(no text: {e})"
        low = t.lower()
        for phrase in ok:
            if phrase.lower() in low:
                say(name, "OK", f"{time.monotonic() - t0:.1f}s '{phrase}'"); return True
        for phrase in bad:
            if phrase.lower() in low:
                i = low.index(phrase.lower())
                say(name, "ERR", f"{time.monotonic() - t0:.1f}s {t[max(0, i - 60):i + 200]}"); screenshot(name); return False
        time.sleep(0.5)
    say(name, "TIMEOUT", f"after {WAIT}s; page: {drv.text()[:300]}"); screenshot(name)
    return False


# ---------------------------------------------------------------- the three sites
def webauthn_io(drv):
    drv.goto("https://webauthn.io/")
    say("capabilities", "OK", drv.js(UVPAA))
    if ATTACH != "all":
        drv.js("for (const b of document.querySelectorAll('button')) if (b.innerText.trim() === 'Advanced Settings') { b.click(); break } return 1;")
        time.sleep(1)
        drv.select("#attachment", ATTACH)
    drv.fill("#input-email", USER)
    drv.click("#register-button")
    if not wait_for(drv, ["Success! Now try to authenticate"], ["Error", "failed", "not allowed", "NotAllowed"], "register"):
        return
    drv.click("#login-button")
    wait_for(drv, ["You're logged in!", "You're logged in"], ["Error", "failed", "not allowed", "NotAllowed"], "authenticate")


def wait_js(drv, expr, name, bad=None):
    """Poll a JavaScript expression until it returns a non-empty string (OK), or bad does (ERR)."""
    t0 = time.monotonic()
    while time.monotonic() - t0 < WAIT:
        try:
            v = drv.js("return String(" + expr + " || '');")
            b = drv.js("return String(" + bad + " || '');") if bad else ""
        except Exception as e:
            v, b = "", ""
        if b:
            say(name, "ERR", f"{time.monotonic() - t0:.1f}s {b}"); screenshot(name); return False
        if v:
            say(name, "OK", f"{time.monotonic() - t0:.1f}s {v[:120]}"); return True
        time.sleep(0.5)
    say(name, "TIMEOUT", f"after {WAIT}s"); screenshot(name)
    return False


def webauthn_me(drv):
    drv.goto("https://webauthn.me/")
    say("capabilities", "OK", drv.js(UVPAA))
    six = drv.js("return document.querySelector('.tutorial-step-6-container').className;")
    if not wait_js(drv, "(document.querySelector('.tutorial-step-1-register').onclick ? 'handler set' : '')", "page-ready"):
        say("page-ready", "INFO", "the Register button has no handler: the page's animation (an <object>) did not load")
        return
    drv.fill(".tutorial-step-1-input", USER)
    drv.click(".tutorial-step-1-register")
    raw = "(document.querySelector('.tutorial-step-3-data-left').innerText.replace('Your rawId','').trim())"
    if not wait_js(drv, raw, "register"):
        return
    drv.click(".tutorial-step-3-next")
    time.sleep(1)
    drv.click(".tutorial-step-4-login")
    done = f"(document.querySelector('.tutorial-step-6-container').className !== {json.dumps(six)} ? document.querySelector('.tutorial-step-6-container').className : '')"
    wait_js(drv, done, "authenticate")


def yubico(drv):
    """The Yubico demo is a wizard; walk it, pressing its main button, and report each page."""
    drv.goto("https://demo.yubico.com/webauthn-technical/registration")
    say("capabilities", "OK", drv.js(UVPAA))
    seen = set()
    for i in range(8):
        page = drv.js("""const v = e => e.offsetParent !== null;
          const bs = [...document.querySelectorAll('button, a, [role=button]')].filter(v).map(b => b.innerText.trim()).filter(t => t && t.length < 25);
          const ins = [...document.querySelectorAll('input')].filter(v).map(e => (e.name || e.id || e.type) + '=' + e.value);
          return JSON.stringify({url: location.pathname, buttons: bs, inputs: ins, text: document.body.innerText.slice(0, 500)});""")
        p = json.loads(page)
        say(f"page{i}", "INFO", f"{p['url']} buttons={p['buttons']} inputs={p['inputs']} :: {p['text']}")
        key = p["url"] + "|" + p["text"][:200]
        if key in seen and i > 0:
            time.sleep(5)
        seen.add(key)
        clicked = drv.js("""const want = ['Next', 'Register', 'Authenticate', 'Login', 'Continue', 'Start', 'Try again'];
          const v = e => e.offsetParent !== null;
          for (const w of want) for (const b of document.querySelectorAll('button, a, [role=button]'))
            if (v(b) && b.innerText.trim().toLowerCase() === w.toLowerCase()) { b.click(); return w; }
          return '';""")
        if not clicked:
            break
        say(f"click{i}", "INFO", clicked)
        time.sleep(8)
    screenshot("end")


SITES = {"webauthn.io": webauthn_io, "webauthn.me": webauthn_me, "yubico": yubico}

if __name__ == "__main__":
    drv = Gecko() if BROWSER == "firefox-snap" else Cdp()
    say("browser", "OK", drv.version)
    try:
        SITES[SITE](drv)
    except Exception as e:
        say("driver", "ERR", f"{type(e).__name__}: {e}"); screenshot("driver")
    finally:
        drv.close()
