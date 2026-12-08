//! Spike linux-hello#154: what one passkey assertion costs on a TPM, command by command.
//!
//! The planned `getAssertion` (spike 0119, ADR-0029): the per-user root key R (an RSA 2048 storage key
//! whose password is the PIN) is loaded under the storage primary; the user's HMAC key H is loaded
//! under R; `TPM2_HMAC(H, SHA-256(rpId))` gives the credential key's password; the credential key C
//! (ECC P-256) is loaded under R and signs. The probe makes R, H and C once, as enrolment and
//! `makeCredential` would, then measures five ways to do the assertion:
//!
//!   A  load everything for each request (R, H, C), then flush it;
//!   B  keep R and H loaded while the session is unlocked; load and flush only C;
//!   C  save R's and H's contexts once (`ContextSave`), and load them back for each request;
//!   D  as C, with one salted session kept open (`continueSession`) for the HMAC, the load and the
//!      signature, instead of one session for each;
//!   E  as D, with the primary flushed, so no object stays loaded between assertions.
//!
//! Then what each object kept loaded adds to a command that uses none of them (GetRandom with 0 to
//! 3 objects loaded): through a resource manager, the cost of restoring and saving them.
//!
//! Then two requests at once (only through a resource manager, `device:/dev/tpmrm0`), and how many
//! credential keys can be loaded side by side before the TPM runs out of object slots.
//!
//! Changes nothing that outlives the run: every object is transient and flushed at the end, nothing
//! is made persistent (`EvictControl`), no NV index is written, and no wrong password is ever sent,
//! so the dictionary-attack counter does not move. A `device:` TPM is refused unless `--hardware` is
//! given, so that a run meant for a software TPM can never reach a real one by mistake.
//!
//!   tpm-cost --tcti swtpm:host=127.0.0.1,port=2321 [--runs 10]
//!   tpm-cost --tcti device:/dev/tpmrm0 --hardware [--runs 10]

use sha2::{Digest as _, Sha256};
use std::collections::BTreeMap;
use std::str::FromStr;
use std::time::{Duration, Instant};
use tss_esapi::attributes::{ObjectAttributesBuilder, SessionAttributesBuilder};
use tss_esapi::constants::tss::{TPM2_RH_NULL, TPM2_ST_HASHCHECK};
use tss_esapi::constants::{PropertyTag, SessionType};
use tss_esapi::handles::{KeyHandle, ObjectHandle, SessionHandle};
use tss_esapi::interface_types::algorithm::{HashingAlgorithm, PublicAlgorithm};
use tss_esapi::interface_types::ecc::EccCurve;
use tss_esapi::interface_types::key_bits::RsaKeyBits;
use tss_esapi::interface_types::resource_handles::Hierarchy;
use tss_esapi::interface_types::session_handles::AuthSession;
use tss_esapi::structures::{
    Auth, Digest, EccPoint, EccScheme, HashScheme, HashcheckTicket, KeyDerivationFunctionScheme,
    KeyedHashScheme, MaxBuffer, Private, Public, PublicBuilder, PublicEccParametersBuilder,
    PublicKeyedHashParameters, RsaExponent, SignatureScheme, SymmetricDefinition,
    SymmetricDefinitionObject,
};
use tss_esapi::tss2_esys::{TPM2B_DIGEST, TPMT_TK_HASHCHECK};
use tss_esapi::utils::{create_restricted_decryption_rsa_public, TpmsContext};
use tss_esapi::{Context, TctiNameConf};

type Res<T> = Result<T, Box<dyn std::error::Error>>;

/// The relying party of the probe's one credential.
const RP_ID: &str = "webauthn.io";
/// The assertion budget of linux-hello#210, for comparison only.
const BUDGET: Duration = Duration::from_millis(700);

/// Times per step, in the order first seen.
#[derive(Default)]
struct Times {
    order: Vec<String>,
    times: BTreeMap<String, Vec<Duration>>,
}

impl Times {
    fn time<T>(&mut self, step: &str, f: impl FnOnce() -> Res<T>) -> Res<T> {
        let t = Instant::now();
        let out = f();
        let d = t.elapsed();
        if !self.times.contains_key(step) {
            self.order.push(step.to_string());
        }
        self.times.entry(step.to_string()).or_default().push(d);
        out.map_err(|e| format!("{step}: {e}").into())
    }

    fn print(&self, title: &str) {
        let runs = self
            .times
            .values()
            .map(|v| v.len())
            .min()
            .unwrap_or(1)
            .max(1);
        let calls: usize = self.times.values().map(|v| v.len()).sum::<usize>() / runs;
        println!("\n{title}: {calls} timed calls per run");
        println!(
            "  {:<58} {:>4} {:>10} {:>10}",
            "step", "n", "median ms", "max ms"
        );
        for step in &self.order {
            let v = &self.times[step];
            println!(
                "  {:<58} {:>4} {:>10.1} {:>10.1}",
                step,
                v.len(),
                ms(median(v)),
                ms(*v.iter().max().unwrap())
            );
        }
    }
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

fn median(v: &[Duration]) -> Duration {
    let mut s = v.to_vec();
    s.sort();
    s[s.len() / 2]
}

fn main() {
    if let Err(e) = run() {
        eprintln!("tpm-cost: {e}");
        std::process::exit(1);
    }
}

fn run() -> Res<()> {
    let args: Vec<String> = std::env::args().collect();
    let arg = |name: &str| {
        args.iter()
            .position(|a| a == name)
            .and_then(|i| args.get(i + 1))
            .cloned()
    };
    let tcti = arg("--tcti")
        .ok_or("usage: tpm-cost --tcti <swtpm:...|device:/dev/tpmrm0 --hardware> [--runs N]")?;
    let hardware = args.iter().any(|a| a == "--hardware");
    let runs: usize = arg("--runs")
        .map(|r| r.parse())
        .transpose()?
        .unwrap_or(10)
        .max(1);
    if tcti.starts_with("device:") && !hardware {
        return Err("a device: TPM is a real one: add --hardware to measure it".into());
    }
    if !(tcti.starts_with("device:") || tcti.starts_with("swtpm:") || tcti.starts_with("mssim:")) {
        return Err("--tcti must be swtpm:..., mssim:... or device:...".into());
    }

    let mut ctx = Context::new(TctiNameConf::from_str(&tcti)?)?;
    describe(&mut ctx, &tcti)?;
    let pin = Auth::try_from(vec![0x5a_u8; 32])?;

    // ---- once: the provider's start, enrolment, makeCredential
    let mut once = Times::default();
    let mut primaries = Vec::new();
    for _ in 0..3 {
        let p = once.time(
            "CreatePrimary storage RSA 2048 (each provider start)",
            || {
                Ok(ctx
                    .execute_with_nullauth_session(|c| {
                        c.create_primary(
                            Hierarchy::Owner,
                            storage_template()?,
                            None,
                            None,
                            None,
                            None,
                        )
                    })?
                    .key_handle)
            },
        )?;
        primaries.push(p);
        flush(&mut ctx, p.into());
    }
    let mut primary = once.time(
        "CreatePrimary storage RSA 2048 (each provider start)",
        || {
            Ok(ctx
                .execute_with_nullauth_session(|c| {
                    c.create_primary(
                        Hierarchy::Owner,
                        storage_template()?,
                        None,
                        None,
                        None,
                        None,
                    )
                })?
                .key_handle)
        },
    )?;
    let s = session(&mut ctx, primary, true)?;
    let r_blobs = once.time("Create R, RSA 2048 storage key (enrolment)", || {
        let c = ctx.execute_with_session(Some(s), |c| {
            c.create(
                primary,
                storage_template()?,
                Some(pin.clone()),
                None,
                None,
                None,
            )
        })?;
        Ok((c.out_public, c.out_private))
    })?;
    end(&mut ctx, s);
    let r = load(&mut ctx, primary, &r_blobs)?;
    ctx.tr_set_auth(r.into(), pin.clone())?;
    let s = session(&mut ctx, r, true)?;
    let h_blobs = once.time("Create H, keyed-hash HMAC key under R (enrolment)", || {
        let c = ctx.execute_with_session(Some(s), |c| {
            c.create(r, hmac_template()?, None, None, None, None)
        })?;
        Ok((c.out_public, c.out_private))
    })?;
    end(&mut ctx, s);
    let s = session(&mut ctx, r, true)?;
    let h =
        ctx.execute_with_session(Some(s), |c| c.load(r, h_blobs.1.clone(), h_blobs.0.clone()))?;
    end(&mut ctx, s);
    let s = session(&mut ctx, r, true)?;
    let value = once.time("HMAC(H, SHA-256(rpId)) (makeCredential)", || {
        Ok(ctx.execute_with_session(Some(s), |c| {
            c.hmac(h.into(), rp_hash()?, HashingAlgorithm::Sha256)
        })?)
    })?;
    end(&mut ctx, s);
    // A TPM has as few as three object slots: with the primary, R and H loaded, Create has no room.
    flush(&mut ctx, h.into());
    let s = session(&mut ctx, r, true)?;
    let c_blobs = once.time(
        "Create C, ECC P-256 credential key under R (makeCredential)",
        || {
            let c = ctx.execute_with_session(Some(s), |c| {
                c.create(
                    r,
                    credential_template()?,
                    Some(Auth::try_from(value.value().to_vec())?),
                    None,
                    None,
                    None,
                )
            })?;
            Ok((c.out_public, c.out_private))
        },
    )?;
    end(&mut ctx, s);
    flush(&mut ctx, r.into());
    once.print("Once (not per assertion)");

    // ---- A: everything per request
    let mut a = Times::default();
    let mut totals_a = Vec::new();
    for _ in 0..runs {
        let t = Instant::now();
        assertion_full(
            &mut ctx, &mut a, primary, &pin, &r_blobs, &h_blobs, &c_blobs,
        )?;
        totals_a.push(t.elapsed());
    }
    a.print("A. load R and H, HMAC, flush H, load C, sign, flush C and R: for each assertion");
    total("A", &totals_a);

    // ---- B: R and H stay loaded
    let r = load(&mut ctx, primary, &r_blobs)?;
    ctx.tr_set_auth(r.into(), pin.clone())?;
    let s = session(&mut ctx, r, true)?;
    let h =
        ctx.execute_with_session(Some(s), |c| c.load(r, h_blobs.1.clone(), h_blobs.0.clone()))?;
    end(&mut ctx, s);
    let mut b = Times::default();
    let mut totals_b = Vec::new();
    let mut b_refused = false;
    for _ in 0..runs {
        let t = Instant::now();
        match rp_value(&mut ctx, &mut b, r, h)
            .and_then(|v| sign_once(&mut ctx, &mut b, r, &v, &c_blobs))
        {
            Ok(()) => totals_b.push(t.elapsed()),
            Err(e) => {
                println!("\nB refused: {e}");
                b_refused = true;
                break;
            }
        }
    }
    b.print("B. R and H stay loaded while unlocked; load and flush C for each assertion (four objects at once)");
    if !totals_b.is_empty() {
        total("B", &totals_b);
    }
    // A refusal can leave the connection out of step with the TPM (the kernel resource manager
    // answers ENOMEM and the response is lost). Close it, which flushes everything it held, and
    // start again on a new one: the primary comes from the same template, so it is the same key
    // and the blobs still load under it. Not timed.
    let (r, h) = if b_refused {
        drop(ctx);
        ctx = Context::new(TctiNameConf::from_str(&tcti)?)?;
        primary = ctx
            .execute_with_nullauth_session(|c| {
                c.create_primary(
                    Hierarchy::Owner,
                    storage_template()?,
                    None,
                    None,
                    None,
                    None,
                )
            })?
            .key_handle;
        let r = load(&mut ctx, primary, &r_blobs)?;
        ctx.tr_set_auth(r.into(), pin.clone())?;
        let s = session(&mut ctx, r, true)?;
        let h =
            ctx.execute_with_session(Some(s), |c| c.load(r, h_blobs.1.clone(), h_blobs.0.clone()))?;
        end(&mut ctx, s);
        println!("(after the refusal, C onwards run on a new connection)");
        (r, h)
    } else {
        (r, h)
    };

    // ---- C: context save and load of R and H
    let r_saved = ctx.context_save(r.into())?;
    let h_saved = ctx.context_save(h.into())?;
    flush(&mut ctx, h.into());
    flush(&mut ctx, r.into());
    let mut c = Times::default();
    let mut totals_c = Vec::new();
    for _ in 0..runs {
        let t = Instant::now();
        let r: KeyHandle = c
            .time("ContextLoad R", || Ok(ctx.context_load(r_saved.clone())?))?
            .into();
        ctx.tr_set_auth(r.into(), pin.clone())?;
        let h: KeyHandle = c
            .time("ContextLoad H", || Ok(ctx.context_load(h_saved.clone())?))?
            .into();
        let value = rp_value(&mut ctx, &mut c, r, h)?;
        c.time("FlushContext H", || Ok(ctx.flush_context(h.into())?))?;
        sign_once(&mut ctx, &mut c, r, &value, &c_blobs)?;
        c.time("FlushContext R", || Ok(ctx.flush_context(r.into())?))?;
        totals_c.push(t.elapsed());
    }
    c.print(
        "C. ContextSave R and H once; ContextLoad them for each assertion (H flushed before C)",
    );
    total("C", &totals_c);

    // ---- D: as C, one session for the whole assertion
    let mut d = Times::default();
    let mut totals_d = Vec::new();
    for _ in 0..runs {
        let t = Instant::now();
        assertion_d(&mut ctx, &mut d, &r_saved, &h_saved, &pin, &c_blobs)?;
        totals_d.push(t.elapsed());
    }
    d.print("D. as C, with one continued session for HMAC, Load C and Sign");
    total("D", &totals_d);

    // ---- E: as D, with the primary flushed. R's context is saved, so nothing in the assertion needs
    // the primary; through a resource manager every object a connection keeps loaded is restored and
    // saved around each command, so one object fewer should make every command cheaper.
    let p_saved = ctx.context_save(primary.into())?;
    flush(&mut ctx, primary.into());
    let mut e = Times::default();
    let mut totals_e = Vec::new();
    for _ in 0..runs {
        let t = Instant::now();
        assertion_d(&mut ctx, &mut e, &r_saved, &h_saved, &pin, &c_blobs)?;
        totals_e.push(t.elapsed());
    }
    e.print("E. as D, with the primary flushed (no object loaded between assertions)");
    total("E", &totals_e);

    // ---- what each loaded object adds to a command that uses none of them
    let (primary_back, overhead) = per_object(&mut ctx, p_saved, &r_saved, &h_saved, runs)?;
    primary = primary_back;
    overhead.print(
        "GetRandom(8), a command that uses no object, with 0 to 3 objects loaded on the connection",
    );

    // ---- two requests at once
    if tcti.starts_with("device:") {
        concurrent(&tcti, &pin, &r_blobs, &h_blobs, &c_blobs, runs)?;
    } else {
        println!("\nTwo at once: skipped, a socket TPM serves one client at a time; run with device:/dev/tpmrm0");
    }

    // ---- object slots
    slots(&mut ctx, primary, &pin, &r_blobs, &c_blobs)?;
    flush(&mut ctx, primary.into());
    println!("\nEvery object made by the probe was flushed; nothing was made persistent.");
    Ok(())
}

fn total(name: &str, v: &[Duration]) {
    let med = median(v);
    println!(
        "  {name} total per assertion: median {:.1} ms, max {:.1} ms; two (Firefox asks twice) {:.1} ms; budget {} ms",
        ms(med), ms(*v.iter().max().unwrap()), 2.0 * ms(med), BUDGET.as_millis()
    );
}

/// TPM vendor and version, so the run says which kind of TPM it measured.
fn describe(ctx: &mut Context, tcti: &str) -> Res<()> {
    let text = |v: Option<u32>| {
        v.map(|v| {
            String::from_utf8_lossy(&v.to_be_bytes())
                .trim_matches(char::from(0))
                .trim()
                .to_string()
        })
        .unwrap_or_default()
    };
    let manufacturer = text(ctx.get_tpm_property(PropertyTag::Manufacturer)?);
    let vendor: String = [
        PropertyTag::VendorString1,
        PropertyTag::VendorString2,
        PropertyTag::VendorString3,
        PropertyTag::VendorString4,
    ]
    .into_iter()
    .map(|p| ctx.get_tpm_property(p).map(text).unwrap_or_default())
    .collect();
    let fw1 = ctx
        .get_tpm_property(PropertyTag::FirmwareVersion1)?
        .unwrap_or(0);
    let fw2 = ctx
        .get_tpm_property(PropertyTag::FirmwareVersion2)?
        .unwrap_or(0);
    println!("TPM: manufacturer {manufacturer:?}, vendor string {vendor:?}, firmware {:x}.{:x}.{:x}.{:x}, through {}",
        fw1 >> 16, fw1 & 0xffff, fw2 >> 16, fw2 & 0xffff, tcti.split(':').next().unwrap_or(""));
    Ok(())
}

/// Strategy D, one assertion: ContextLoad R and H, one continued salted session for the HMAC, the
/// load of C and the signature; H flushed before C is loaded; everything flushed at the end.
fn assertion_d(
    ctx: &mut Context,
    t: &mut Times,
    r_saved: &TpmsContext,
    h_saved: &TpmsContext,
    pin: &Auth,
    c_blobs: &(Public, Private),
) -> Res<()> {
    let r: KeyHandle = t
        .time("ContextLoad R", || Ok(ctx.context_load(r_saved.clone())?))?
        .into();
    ctx.tr_set_auth(r.into(), pin.clone())?;
    let h: KeyHandle = t
        .time("ContextLoad H", || Ok(ctx.context_load(h_saved.clone())?))?
        .into();
    let s = t.time("StartAuthSession, salted to R, continued", || {
        session_continued(ctx, r)
    })?;
    let value = t.time("HMAC(H, SHA-256(rpId))", || {
        Ok(ctx.execute_with_session(Some(s), |c| {
            c.hmac(h.into(), rp_hash()?, HashingAlgorithm::Sha256)
        })?)
    })?;
    t.time("FlushContext H", || Ok(ctx.flush_context(h.into())?))?;
    let c = t.time("Load C under R (PIN)", || {
        Ok(ctx.execute_with_session(Some(s), |c| c.load(r, c_blobs.1.clone(), c_blobs.0.clone()))?)
    })?;
    ctx.tr_set_auth(c.into(), Auth::try_from(value.value().to_vec())?)?;
    let (attributes, mask) = SessionAttributesBuilder::new()
        .with_continue_session(true)
        .with_decrypt(true)
        .with_encrypt(false)
        .build();
    ctx.tr_sess_set_attributes(s, attributes, mask)?;
    let digest = Digest::try_from(Sha256::digest(b"authenticatorData || clientDataHash").to_vec())?;
    t.time("Sign with C (ECDSA P-256)", || {
        Ok(ctx.execute_with_session(Some(s), |x| {
            x.sign(
                c,
                digest.clone(),
                SignatureScheme::EcDsa {
                    hash_scheme: HashScheme::new(HashingAlgorithm::Sha256),
                },
                null_ticket()?,
            )
        })?)
    })?;
    t.time("FlushContext session", || {
        end(ctx, s);
        Ok(())
    })?;
    t.time("FlushContext C", || Ok(ctx.flush_context(c.into())?))?;
    t.time("FlushContext R", || Ok(ctx.flush_context(r.into())?))?;
    Ok(())
}

/// Times GetRandom, which touches no object, with 0, 1, 2 and 3 objects loaded on this connection
/// (nothing, then the primary, R and H, brought back from their saved contexts). Through a resource
/// manager the difference between the rows is what restoring and saving each object costs; on a
/// socket TPM the rows should be the same. Returns the primary, loaded again.
fn per_object(
    ctx: &mut Context,
    p_saved: TpmsContext,
    r_saved: &TpmsContext,
    h_saved: &TpmsContext,
    runs: usize,
) -> Res<(KeyHandle, Times)> {
    let mut t = Times::default();
    let random = |ctx: &mut Context, t: &mut Times, n: usize| -> Res<()> {
        for _ in 0..runs {
            t.time(&format!("{n} objects loaded"), || Ok(ctx.get_random(8)?))?;
        }
        Ok(())
    };
    random(ctx, &mut t, 0)?;
    let primary: KeyHandle = ctx.context_load(p_saved)?.into();
    random(ctx, &mut t, 1)?;
    let r = ctx.context_load(r_saved.clone())?;
    random(ctx, &mut t, 2)?;
    let h = ctx.context_load(h_saved.clone())?;
    random(ctx, &mut t, 3)?;
    flush(ctx, h);
    flush(ctx, r);
    Ok((primary, t))
}

/// Strategy A: one assertion that loads R, H and C, and flushes them after.
fn assertion_full(
    ctx: &mut Context,
    t: &mut Times,
    primary: KeyHandle,
    pin: &Auth,
    r_blobs: &(Public, Private),
    h_blobs: &(Public, Private),
    c_blobs: &(Public, Private),
) -> Res<()> {
    let r = t.time("Load R under the primary", || load(ctx, primary, r_blobs))?;
    ctx.tr_set_auth(r.into(), pin.clone())?;
    let s = t.time("StartAuthSession, salted to R", || session(ctx, r, true))?;
    let h = t.time("Load H under R (PIN)", || {
        Ok(ctx.execute_with_session(Some(s), |c| c.load(r, h_blobs.1.clone(), h_blobs.0.clone()))?)
    })?;
    t.time("end: FlushContext of the used session", || {
        end(ctx, s);
        Ok(())
    })?;
    let value = rp_value(ctx, t, r, h);
    t.time("FlushContext H", || Ok(ctx.flush_context(h.into())?))?;
    let signed = value.and_then(|v| sign_once(ctx, t, r, &v, c_blobs));
    t.time("FlushContext R", || Ok(ctx.flush_context(r.into())?))?;
    signed
}

/// HMAC for the relying party with H loaded under R: the credential key's password.
fn rp_value(ctx: &mut Context, t: &mut Times, r: KeyHandle, h: KeyHandle) -> Res<Digest> {
    let s = t.time("StartAuthSession, salted to R", || session(ctx, r, true))?;
    let value = t.time("HMAC(H, SHA-256(rpId))", || {
        Ok(ctx.execute_with_session(Some(s), |c| {
            c.hmac(h.into(), rp_hash()?, HashingAlgorithm::Sha256)
        })?)
    });
    t.time("end: FlushContext of the used session", || {
        end(ctx, s);
        Ok(())
    })?;
    value
}

/// Load C under R with its password, sign, flush C.
fn sign_once(
    ctx: &mut Context,
    t: &mut Times,
    r: KeyHandle,
    value: &Digest,
    c_blobs: &(Public, Private),
) -> Res<()> {
    let s = t.time("StartAuthSession, salted to R", || session(ctx, r, true))?;
    let c = t.time("Load C under R (PIN)", || {
        Ok(ctx.execute_with_session(Some(s), |c| c.load(r, c_blobs.1.clone(), c_blobs.0.clone()))?)
    });
    t.time("end: FlushContext of the used session", || {
        end(ctx, s);
        Ok(())
    })?;
    let c = c?;
    ctx.tr_set_auth(c.into(), Auth::try_from(value.value().to_vec())?)?;
    let digest = Digest::try_from(Sha256::digest(b"authenticatorData || clientDataHash").to_vec())?;
    let s = t.time("StartAuthSession, salted to R", || session(ctx, r, false))?;
    let signed = t.time("Sign with C (ECDSA P-256)", || {
        Ok(ctx.execute_with_session(Some(s), |x| {
            x.sign(
                c,
                digest.clone(),
                SignatureScheme::EcDsa {
                    hash_scheme: HashScheme::new(HashingAlgorithm::Sha256),
                },
                null_ticket()?,
            )
        })?)
    });
    t.time("end: FlushContext of the used session", || {
        end(ctx, s);
        Ok(())
    })?;
    t.time("FlushContext C", || Ok(ctx.flush_context(c.into())?))?;
    signed.map(|_| ())
}

/// Two threads, each with its own connection through the resource manager, each running strategy A.
fn concurrent(
    tcti: &str,
    pin: &Auth,
    r_blobs: &(Public, Private),
    h_blobs: &(Public, Private),
    c_blobs: &(Public, Private),
    runs: usize,
) -> Res<()> {
    println!("\nTwo at once: two connections, each making its primary, then {runs} assertions (strategy A) each, side by side");
    let start = Instant::now();
    let handles: Vec<_> = (0..2)
        .map(|i| {
            let (tcti, pin, r, h, c) = (
                tcti.to_string(),
                pin.clone(),
                r_blobs.clone(),
                h_blobs.clone(),
                c_blobs.clone(),
            );
            std::thread::spawn(move || -> Result<(usize, usize, Duration), String> {
                let mut ctx =
                    Context::new(TctiNameConf::from_str(&tcti).map_err(|e| e.to_string())?)
                        .map_err(|e| e.to_string())?;
                let primary = ctx
                    .execute_with_nullauth_session(|c| {
                        c.create_primary(
                            Hierarchy::Owner,
                            storage_template()?,
                            None,
                            None,
                            None,
                            None,
                        )
                    })
                    .map_err(|e| e.to_string())?
                    .key_handle;
                let t0 = Instant::now();
                let (mut ok, mut failed) = (0, 0);
                let mut t = Times::default();
                for _ in 0..runs {
                    match assertion_full(&mut ctx, &mut t, primary, &pin, &r, &h, &c) {
                        Ok(()) => ok += 1,
                        Err(e) => {
                            failed += 1;
                            println!("  thread {i}: {e}");
                        }
                    }
                }
                flush(&mut ctx, primary.into());
                Ok((ok, failed, t0.elapsed()))
            })
        })
        .collect();
    for (i, h) in handles.into_iter().enumerate() {
        match h.join().map_err(|_| "a thread panicked")? {
            Ok((ok, failed, d)) => println!(
                "  thread {i}: {ok} assertions done, {failed} failed, {:.1} ms per assertion",
                ms(d) / runs as f64
            ),
            Err(e) => println!("  thread {i}: could not start: {e}"),
        }
    }
    println!("  wall clock for both: {:.1} ms", ms(start.elapsed()));
    Ok(())
}

/// Loads C again and again under one R, keeping every copy loaded, until the TPM refuses or 32 are in.
fn slots(
    ctx: &mut Context,
    primary: KeyHandle,
    pin: &Auth,
    r_blobs: &(Public, Private),
    c_blobs: &(Public, Private),
) -> Res<()> {
    let r = load(ctx, primary, r_blobs)?;
    ctx.tr_set_auth(r.into(), pin.clone())?;
    let mut loaded = Vec::new();
    let mut refusal = None;
    for _ in 0..32 {
        let s = session(ctx, r, true)?;
        let got =
            ctx.execute_with_session(Some(s), |c| c.load(r, c_blobs.1.clone(), c_blobs.0.clone()));
        end(ctx, s);
        match got {
            Ok(k) => loaded.push(k),
            Err(e) => {
                refusal = Some(e.to_string());
                break;
            }
        }
    }
    println!(
        "\nObject slots: with the primary and R loaded, {} credential keys loaded side by side{}",
        loaded.len(),
        refusal
            .map(|e| format!("; the next was refused: {e}"))
            .unwrap_or_else(|| " (stopped at 32, none refused)".to_string())
    );
    for k in loaded {
        flush(ctx, k.into());
    }
    flush(ctx, r.into());
    Ok(())
}

fn load(ctx: &mut Context, parent: KeyHandle, blobs: &(Public, Private)) -> Res<KeyHandle> {
    Ok(ctx.execute_with_nullauth_session(|c| c.load(parent, blobs.1.clone(), blobs.0.clone()))?)
}

/// A salted HMAC session as the provider makes them: AES-128-CFB parameter encryption, the command's
/// always, the answer's when `answer_too` (Sign's answer cannot be encrypted).
fn session(ctx: &mut Context, salt: KeyHandle, answer_too: bool) -> Res<AuthSession> {
    let s = ctx
        .start_auth_session(
            Some(salt),
            None,
            None,
            SessionType::Hmac,
            SymmetricDefinition::AES_128_CFB,
            HashingAlgorithm::Sha256,
        )?
        .ok_or("the TPM gave no session")?;
    let (attributes, mask) = SessionAttributesBuilder::new()
        .with_decrypt(true)
        .with_encrypt(answer_too)
        .build();
    ctx.tr_sess_set_attributes(s, attributes, mask)?;
    Ok(s)
}

/// As [`session`], kept open after each command (`continueSession`), both directions encrypted.
fn session_continued(ctx: &mut Context, salt: KeyHandle) -> Res<AuthSession> {
    let s = ctx
        .start_auth_session(
            Some(salt),
            None,
            None,
            SessionType::Hmac,
            SymmetricDefinition::AES_128_CFB,
            HashingAlgorithm::Sha256,
        )?
        .ok_or("the TPM gave no session")?;
    let (attributes, mask) = SessionAttributesBuilder::new()
        .with_continue_session(true)
        .with_decrypt(true)
        .with_encrypt(true)
        .build();
    ctx.tr_sess_set_attributes(s, attributes, mask)?;
    Ok(s)
}

fn end(ctx: &mut Context, s: AuthSession) {
    let h: SessionHandle = s.into();
    let _ = ctx.flush_context(h.into());
}

fn flush(ctx: &mut Context, h: ObjectHandle) {
    let _ = ctx.flush_context(h);
}

fn rp_hash() -> tss_esapi::Result<MaxBuffer> {
    MaxBuffer::try_from(Sha256::digest(RP_ID.as_bytes()).to_vec())
}

/// The ticket an unrestricted key signs an outside digest with: the null hierarchy's.
fn null_ticket() -> tss_esapi::Result<HashcheckTicket> {
    HashcheckTicket::try_from(TPMT_TK_HASHCHECK {
        tag: TPM2_ST_HASHCHECK,
        hierarchy: TPM2_RH_NULL,
        digest: TPM2B_DIGEST::default(),
    })
}

/// The provider's storage template: restricted RSA 2048 decryption with AES-128-CFB (`keys.rs`).
fn storage_template() -> tss_esapi::Result<Public> {
    create_restricted_decryption_rsa_public(
        SymmetricDefinitionObject::AES_128_CFB,
        RsaKeyBits::Rsa2048,
        RsaExponent::default(),
    )
}

/// H: a keyed-hash HMAC-SHA256 key, as the provider's history key (`proof_template`).
fn hmac_template() -> tss_esapi::Result<Public> {
    let attributes = ObjectAttributesBuilder::new()
        .with_fixed_tpm(true)
        .with_fixed_parent(true)
        .with_sensitive_data_origin(true)
        .with_user_with_auth(true)
        .with_sign_encrypt(true)
        .build()?;
    PublicBuilder::new()
        .with_public_algorithm(PublicAlgorithm::KeyedHash)
        .with_name_hashing_algorithm(HashingAlgorithm::Sha256)
        .with_object_attributes(attributes)
        .with_keyed_hash_parameters(PublicKeyedHashParameters::new(
            KeyedHashScheme::HMAC_SHA_256,
        ))
        .with_keyed_hash_unique_identifier(Digest::default())
        .build()
}

/// C: ECDSA P-256 with SHA-256, made in and bound to the TPM, used with its password, noDA (spike 0119).
fn credential_template() -> tss_esapi::Result<Public> {
    let attributes = ObjectAttributesBuilder::new()
        .with_fixed_tpm(true)
        .with_fixed_parent(true)
        .with_sensitive_data_origin(true)
        .with_user_with_auth(true)
        .with_sign_encrypt(true)
        .with_no_da(true)
        .build()?;
    PublicBuilder::new()
        .with_public_algorithm(PublicAlgorithm::Ecc)
        .with_name_hashing_algorithm(HashingAlgorithm::Sha256)
        .with_object_attributes(attributes)
        .with_ecc_parameters(
            PublicEccParametersBuilder::new()
                .with_ecc_scheme(EccScheme::EcDsa(HashScheme::new(HashingAlgorithm::Sha256)))
                .with_curve(EccCurve::NistP256)
                .with_is_signing_key(true)
                .with_is_decryption_key(false)
                .with_restricted(false)
                .with_symmetric(SymmetricDefinitionObject::Null)
                .with_key_derivation_function_scheme(KeyDerivationFunctionScheme::Null)
                .build()?,
        )
        .with_ecc_unique_identifier(EccPoint::default())
        .build()
}
