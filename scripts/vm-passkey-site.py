#!/usr/bin/env python3
"""A small website for vm-test-passkey-browser.sh, in the VM only: it makes a passkey and signs in with it.

It checks what a real website checks (the challenge, the origin, the website's id, that the person was
present and verified, and the signature) and prints one JSON line per answer. The page only ever
shows one of the words made, signed, refused and wrong; the reason is in the line.
The page starts by itself: /?step=make, /?step=signin (names the passkey) or /?step=any (names none).
"""
import base64
import hashlib
import http.server
import json
import os

from fido2.cose import CoseKey
from fido2.webauthn import AttestationObject, AuthenticatorData

PORT = 8649
ORIGIN = f"http://localhost:{PORT}"
RP = "localhost"
PAGE = """<!doctype html><meta charset=utf-8><title>passkey check</title>
<body style="font:24px sans-serif"><p id=out>waiting</p><script>
const step = new URLSearchParams(location.search).get('step');
const b64 = b => btoa(String.fromCharCode(...new Uint8Array(b)));
const raw = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));
const post = body => fetch('/answer', {method: 'POST', body: JSON.stringify({step, agent: navigator.userAgent, ...body})}).then(r => r.text());
addEventListener('load', async () => { try {
  const start = await (await fetch('/start')).json();
  if (step === 'make') {
    const made = await navigator.credentials.create({publicKey: {challenge: raw(start.challenge),
      rp: {id: 'localhost', name: 'Passkey check'}, user: {id: raw('bGg='), name: 'lh', displayName: 'LH'},
      pubKeyCredParams: [{type: 'public-key', alg: -7}, {type: 'public-key', alg: -257}], timeout: 60000,
      hints: ['security-key'], authenticatorSelection: {authenticatorAttachment: 'cross-platform',
      residentKey: 'required', requireResidentKey: true, userVerification: 'required'}}});
    out.textContent = await post({id: b64(made.rawId), client: b64(made.response.clientDataJSON), data: b64(made.response.attestationObject)});
  } else {
    const allowCredentials = step === 'any' ? [] : [{type: 'public-key', id: raw(start.id), transports: ['usb']}];
    const got = await navigator.credentials.get({publicKey: {challenge: raw(start.challenge), rpId: 'localhost',
      timeout: 60000, hints: ['security-key'], userVerification: 'required', allowCredentials}});
    out.textContent = await post({id: b64(got.rawId), client: b64(got.response.clientDataJSON), data: b64(got.response.authenticatorData),
      signature: b64(got.response.signature), user: got.response.userHandle ? b64(got.response.userHandle) : null});
  }
} catch (e) { out.textContent = await post({error: e.name + ': ' + e.message}); } });
</script>"""

kept = {}  # the challenge handed out last, and the passkey made last


def verify(answer):
    """The answer of the browser, checked; returns what was proved and raises if anything is wrong."""
    client_raw = base64.b64decode(answer["client"])
    client = json.loads(client_raw)
    making = answer["step"] == "make"
    sent = base64.urlsafe_b64decode(client["challenge"] + "==")
    if sent != kept.pop("challenge", None):
        raise ValueError("another challenge")
    if client["type"] != ("webauthn.create" if making else "webauthn.get") or client["origin"] != ORIGIN:
        raise ValueError(f"wrong type or origin: {client['type']} {client['origin']}")
    raw = base64.b64decode(answer["data"])
    data = AttestationObject(raw).auth_data if making else AuthenticatorData(raw)
    if data.rp_id_hash != hashlib.sha256(RP.encode()).digest():
        raise ValueError("made for another website")
    if not data.is_user_present() or not data.is_user_verified():
        raise ValueError("the person was not verified")
    if making:
        kept["id"], kept["key"] = data.credential_data.credential_id, dict(data.credential_data.public_key)
        return "made"
    if base64.b64decode(answer["id"]) != kept["id"]:
        raise ValueError("another passkey")
    CoseKey.parse(kept["key"]).verify(raw + hashlib.sha256(client_raw).digest(), base64.b64decode(answer["signature"]))
    if answer["step"] == "any" and base64.b64decode(answer["user"] or "") != b"lh":
        raise ValueError("no account named")
    return "signed"


class Site(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        """No access log: the answers are the log."""

    def reply(self, body, kind):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):
        if self.path == "/start":
            kept["challenge"] = os.urandom(32)
            self.reply(json.dumps({k: base64.b64encode(kept[k]).decode() for k in ("challenge", "id") if k in kept}), "application/json")
        elif self.path.startswith("/?"):
            self.reply(PAGE, "text/html")
        else:
            self.send_error(404)

    def do_POST(self):
        answer = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        try:
            why = answer.get("error", "")
            word = "refused" if why else verify(answer)
        except Exception as error:  # any failure is an answer the check must see
            word, why = "wrong", f"{type(error).__name__}: {error}"
        print(json.dumps({"step": answer["step"], "result": word, "why": why, "agent": answer["agent"]}), flush=True)
        self.reply({"made": "made", "signed": "signed", "refused": "refused"}.get(word, "wrong"), "text/plain")


# Plain HTTP on purpose: it listens inside the VM only, and browsers offer passkeys on localhost without
# HTTPS, while they refuse them behind a certificate they do not know.
http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Site).serve_forever()  # NOSONAR python:S5332, see above
