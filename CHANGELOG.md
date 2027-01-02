# Changelog

## 0.3.0 — 2027-01-02

Pin this instead of 0.2.0. The 0.2.0 checker returns VERIFIED for two kinds of
false claim, described first below, and both fixes are in trusted modules.

The certificate schema is still `certkit/1`, so nothing needs to be re-emitted.
On the twelve conformance cases that shipped with 0.2.0 every verdict is the
same under both checkers, and two abstain reasons are worded differently. What
changes for a consumer is the Python API, the CLI's exit status and the minimum
Python version. "What callers must change" below collects all of it.

**Why 0.3.0 and not 0.2.1.** Callers have to change code, and 0.2.0 already
carried its own breaking change in the minor number. A patch number would tell
a consumer that moving the pin is safe without reading this page, and it is
not: `bundle_verdict(results)` raises, a pencil certificate checked through the
CLI exits 1 where it exited 0, an IO or internal error exits 2 where it exited
1, and Python 3.9 and 3.10 are no longer supported.

### Two false VERIFIED verdicts in 0.2.0 are closed

Both are in the trusted checker. Both reproduce on the `v0.2.0` tag, both are
refused here, and each has regression tests.

- **A forged copy could borrow a genuine certificate's verdict**
  (`certkit-330`, 2026-09-23). `_verify` read the memo by `content_hash` before
  it checked the seal, and `check_bundle`'s index kept the last certificate per
  hash. A copy of a genuine certificate with an altered claim and the original
  hash, placed after the original in a bundle, never reached `verify_seal`, and
  a certificate depending on that hash read the altered claim with the genuine
  VERIFIED. For diag(1, 2, 10), whose smallest eigenvalue is 1, a bundle
  verified λ_min ∈ [1.99, 2.01]. Unsealed certificates now bypass the memo and
  are left out of the index, so a dependent's verdict no longer depends on
  bundle order (`tests/test_composition.py`). A single certificate with no
  dependency was never affected.
- **A tiny off-diagonal could drop out of the float sweep** (`certkit-vj5`,
  2026-10-17). In `backward_error.sweep`, the tridiagonal route behind
  `sturm_be`, a nonzero off-diagonal `b` whose square rounds to exactly 0.0
  (0 < |b| ≤ 0x1.6a09e667f3bccp-538, about 1.57e-162) passed the "normal or
  exactly zero" guard. The sweep then factored diag(a) in place of A, while the
  perturbation bound charged only 2u|b|. [[0, b], [b, 0]] with b = 1e-200 has
  one eigenvalue below b/2, and a claim of two verified in the dense, CSR and
  Pauli encodings alike. Such an off-diagonal is now refused, so these
  operators abstain under `sturm_be`, true claims included
  (`tests/test_backward.py`). The guard item in `REVIEW-jcb.md` had been ticked
  before this was found; its re-review is tracked as `certkit-xc5`.

### What callers must change

Collected from the entries below, which give the reasons.

- **Pass the operator to `bundle_verdict`.** `bundle_verdict(results)` raises
  TypeError. Use `bundle_verdict(results, operator_ref=operator_ref(a_enc))`,
  and add `metric_ref=operator_ref(s_enc)` for a pencil.
- **Read `claim_kind` and `metric_ref` before `enclosure`.** `Verdict` has two
  new fields, `operator_ref` and `metric_ref`. Code that compares or serialises
  a `Verdict` sees them.
- **Ask the CLI the question you mean.** `certkit check --require-kind KIND
  --operator-ref REF` refuses a true claim of another kind or about another
  operator. A pencil certificate now exits 1 through the CLI.
- **Treat exit status 2 as "no verdict".** 0 is VERIFIED, 1 is ABSTAIN, and 2
  is a usage, IO or internal error. Under 0.2.0 a missing file exited 1.
- **Do not match on the old abstain wording.** See "Abstain reasons" below.
- **Use Python 3.11 or newer.**

### The producer reaches banded operators past bandwidth 1

Producer-side only. No trusted module, rule or certificate field changed, and
every certificate the old producer emitted still checks the same way.

`sturm_be` has counted eigenvalues of banded operators up to `MAX_BANDWIDTH`
since `certkit-4ue`, but the producer could rarely hand it a certificate
there. Outside the dense and tridiagonal cases `_ground_state` ran three
passes of 120-step Lanczos and `_choose_beta` returned the midpoint of two
Ritz values. Measured on 38 banded operators through the real checker: 4
verified, 2 of them with a width below 1e-9. Three causes: β above dozens of
eigenvalues (all 24 disordered bands, with a converged vector); a restart from
a converged vector that turned it into noise; and no convergence test.

- New untrusted module `certkit/producer_banded.py`. For a CSR operator of
  bandwidth up to `MAX_BANDWIDTH` it brackets λ₁ and λ₂ by the float banded
  LDLᵀ count at many shifts per pass, runs inverse iteration just below λ₁,
  and picks β by count. All 38 operators verify, widths 2e-12 or less.
- `_ground_state` routes banded operators there, after the dense and LAPACK
  tridiagonal routes. `_choose_beta` returns its β for bandwidth above 1.
- The Lanczos fallback (Pauli sums, wide CSR) runs once, to a residual test,
  with thick restarts. `_lanczos_ground_state` keeps its signature.
- The tridiagonal route no longer needs scipy to be tight: without it the
  fallback is the banded solver, not Lanczos.
- `tests/test_producer_banded.py`: 16 tests. `tests/test_trust_boundary.py`
  also bans the new module from the trusted side.

Not changed: Pauli sums past `DENSE_LIMIT` still have only the Gershgorin
route, and a degenerate ground state still abstains.

### Python 3.11 and up; CI checks the bare checker on 3.11, 3.13 and 3.14

`requires-python` moves from `>=3.9` to `>=3.11`. Python 3.9 and 3.10 are past
their end of life, and GitHub's `ubuntu-latest` image no longer offers 3.9: the
3.9 conformance job failed at `actions/setup-python` before any certkit code
ran, so the old floor had become a claim nothing exercised. The last green 3.9
run was on `c2582aa`; no trusted module has changed since, but
nothing checks that from here on.

The conformance matrix is now 3.11, 3.13 and 3.14: the floor, and the two
versions it already covered. The full test job stays on 3.12. The checker's own
hard requirement is unchanged: `math.nextafter`, which Python 3.9 introduced.

### A VERIFIED names its claim kind, operator and pencil, and callers can require them

`check()` and `certkit check` verified any true claim, and nothing bound the
verdict to the question the caller meant (`certkit-1vm`):

- On an operator whose smallest eigenvalue is 1, three claims printed VERIFIED
  and exited 0: a `residual` claim that some eigenvalue lies in [49.5, 50.5], a
  `rayleigh` upper bound of 1e300 and a `gershgorin` lower bound of -1e300.
- A `gen_gershgorin_rayleigh` claim with `metric_ref` equal to `operator_ref`
  printed `VERIFIED lambda_min_enclosure ... [0.4, 1.1]` for an A whose
  smallest eigenvalue is 100. With S = A every eigenvalue of the pencil is 1,
  so the claim is true of the pencil and false as read.
- `bundle_verdict` returned the tightest VERIFIED of the requested kind about
  any operator or pencil in the bundle. A pencil caller who passed [A, S] got
  λ_min(S) = 1.990, while λ_min(A, S) = 49.84.

What changed:

- `Verdict` has two new fields, `operator_ref` and `metric_ref`, filled from
  the claim. `metric_ref` is None unless the verdict is about the pencil
  A x = λ S x. Only `gen_gershgorin_rayleigh` sets it, because it is the only
  rule that reads S. A claim under any other rule that names a `metric_ref` is
  still a claim about A alone. A pencil verdict prints
  `of the pencil (A, S), metric_ref ...`.
- `bundle_verdict(results, kind, *, operator_ref, metric_ref=None)` returns
  only a verdict about that operator. It treats the operator as a standard
  eigenproblem unless `metric_ref` names the pencil's S.
- `certkit check --require-kind KIND --operator-ref REF` turns a VERIFIED of
  another kind, or about another operator, into ABSTAIN with exit 1. For one
  certificate the reason starts `scope:`.
- `certkit check` no longer answers with a pencil verdict. With one operator
  file the pencil can only be S = A.
- The README guarantee is now stated per claim kind and for pencils.
  INTEGRATION.md and TCB.md say what exit 0 does and does not mean.

**What callers must change:**

- **`bundle_verdict(results)` now raises TypeError.** Pass the operator you
  mean: `bundle_verdict(results, operator_ref=operator_ref(a_enc))`. For a
  pencil, also pass `metric_ref=operator_ref(s_enc)`.
- **Callers of `check()` that read `verdict.enclosure` as the smallest
  eigenvalue** must also check `verdict.claim_kind == "lambda_min_enclosure"`
  and `verdict.metric_ref is None`.
- **Consumers of `certkit check`** should pass
  `--require-kind lambda_min_enclosure`, or whatever kind they act on. Without
  it, exit 0 for one certificate still means "a true claim of the printed
  kind".
- **Pencil certificates checked through the CLI** now exit 1 where they used
  to exit 0. Such a certificate can only have verified with S = A.
- **Code that compares or serialises `Verdict`** sees the two new fields. They
  are the only reason `tests/platform_digest.txt` was regenerated: no verdict,
  and no CLI output, changed on the conformance cases.

The certificate schema is unchanged. A distinct claim kind for pencils would
let `--require-kind` alone tell λ_min(A, S) from λ_min(A). That is a schema
change and needs a coordinated release, so it is left as a follow-up.

### Hostile JSON abstains instead of crashing; CLI exit 2 means no verdict

`check()`, `check_bundle()` and `certkit check` used to raise on JSON that no
producer would emit:

- a lone UTF-16 surrogate (UnicodeEncodeError while sealing);
- a list or object where a rule name, `operator_ref` or operator `kind`
  belongs (TypeError);
- a hex float of 2^1024 or more (OverflowError);
- nesting too deep for `json` (RecursionError);
- a complex Hermitian metric operator for `gen_gershgorin_rayleigh`
  (AttributeError);
- a bundle that is not a list.

All of them now abstain. `digest()` raises `SchemaError` for input with no
canonical form, and `h2f()` raises it on overflow. `gen_gershgorin_rayleigh`
now checks the kind of S. `_verify_uncached` turns any exception it did not
anticipate into ABSTAIN, naming the exception type.

The CLI now exits 2 for a usage, IO or internal error, so a crash no longer
looks like ABSTAIN (exit 1). Unparseable input is still a malformed
certificate and gets ABSTAIN. `conformance/run.py` now fails any case whose
exit status is neither 0 nor 1. Every ABSTAIN case now pins a
`reason_contains`, matched against stdout only, so a traceback cannot satisfy
it. Checker output on the fourteen conformance cases is unchanged, and so is
`tests/platform_digest.txt` (`certkit-3zr`).

### A tight (Temple/inertia) route for complex Hermitian operators

`hermitian_temple_inertia`: the complex analogue of `temple_inertia`, closing
the gap `certkit-3ta` left open. An interval LDL^H factorization of
`A - beta*I` over `CIv` (`checker.count_eigenvalues_below_hermitian`) counts
sign-determined pivots via Sylvester's law of inertia for Hermitian
congruence, discharging the Temple gap parameter inline exactly like the
real route does, rather than trusting it from the witness. Needed one new
primitive in the trusted `interval.py`, `CIv.scale` (multiplication by a real
interval scalar — the real-scalar sibling `CIv.__truediv__`'s real-divisor
restriction already had). Tested in `tests/test_complex_temple_inertia.py`
against `numpy.linalg.eigvalsh`, against the real route on real-embedded
matrices, and for the usual abstain-not-degrade cases (gap too tight, lying
`beta`, tampered witness, cross-kind dispatch) (`certkit-1y7`).

### Conformance suite now covers the banded `sturm_be` route

`conformance/` grows from twelve cases to fourteen: `verified_banded_sturm_be`
(a correct `eigenvalue_count_below` claim on a genuinely banded, bandwidth-3
operator, verified through `_rule_sturm_be`'s `NotTridiagonal` fallback to
`count_eigenvalues_below_backward_banded`) and
`abstain_banded_sturm_be_tampered` (the same route, a lying count claim, must
abstain). Previously every frozen case was tridiagonal or dense, so a
regression specific to the banded backward-error path had no conformance
coverage at all — `tests/` covered it in-process, but a consumer running only
`conformance/run.py` against a pinned release did not (`certkit-2sc`).

### `sturm_be` counts banded operators up to `MAX_BANDWIDTH`

`sturm_be` abstained on any operator of bandwidth above 1 ("operator is not
tridiagonal"). It now falls back to `count_eigenvalues_below_backward_banded`
for bandwidth up to `MAX_BANDWIDTH` (64): a plain-float banded LDLᵀ sweep whose
perturbation is bounded at run time, by rebuilding L D Lᵀ from the computed
factors in `Iv` and comparing it with the operator's exact entries. Two sweeps
at β ± δ must agree, or the rule abstains (`certkit-4ue`). No rounding budget
is transcribed for this route.

Verdict change: a true `eigenvalue_count_below` claim under `sturm_be` on such
an operator abstained in 0.2.0 and verifies now. Tridiagonal operators take the
same sweep as before.

`count_eigenvalues_below_backward_banded` is exported from `certkit`. The route
has a written soundness review with a human sign-off (`REVIEW-dyi.md`,
2026-09-27), and `BandedBackwardError.lean` covers its real-number claims
(`certkit-sp1`). What Lean does not cover there is listed in the README under
"Not done yet".

### Abstain reasons say which way a certificate failed

No verdict changes. The `reason` text does, so a consumer that matches on it
must update (`certkit-85m`).

- A claimed interval that shares no point with the re-derived enclosure now
  reads "claimed interval is disjoint from the re-derived enclosure". A claim
  that overlaps it but is too tight keeps "tighter than the re-derived
  enclosure".
- The checker looks at a document's shape before its seal. Input that was never
  a certificate (not an object, another schema, no claim or witness) now says
  so. "content hash mismatch: certificate was modified" is kept for a
  certificate-shaped document whose hash is wrong.

### Platform assumptions are probed, and checker output is compared across architectures

Tests and CI only. `tests/probe_platform.py` tests TCB.md section 1 on the
machine it runs on: binary64, `+ - * /` and `sqrt` correctly rounded against
exact rationals, `nextafter`, no FMA contraction and no extended precision.
`tests/digest_outputs.py` hashes the checker's raw output on every conformance
case, and CI compares the result with `tests/platform_digest.txt`, recorded on
macOS arm64. The CI runner is x86_64 Linux, so a green run shows that the two
print the same bytes (`certkit-8hn`). `tests/test_platform_digest.py` fails
when the golden's case list no longer matches the manifest (`certkit-2pj`).

### Lean

Mathematics only. As TCB.md section 4 says, none of this proves that the Python
computes what a theorem names.

- `sweep_row_bound` in `Soundness.lean`: the row sums `backward_error.sweep`
  accumulates dominate ‖A − Ã‖_∞ (`certkit-62j`). `Soundness.lean` now holds
  nine theorems.
- `BandedBackwardError.lean`: the LDLᵀ reconstruction formula and row-sum
  coverage for the banded route (`certkit-sp1`).
- `HermitianInertia.lean`: the LDLᴴ reconstruction and Sylvester's law of
  inertia for the Hermitian congruence the complex tight route relies on
  (`certkit-v3e`).
- `SweepEndToEnd.lean`: joins the tridiagonal sweep lemmas into one theorem,
  `sweep_bracket_count`. If two sweeps satisfy the one-rounding model, their
  runtime bounds are covered by the margins to β, and their counts agree, then
  that count is the number of eigenvalues of A below β. The one-rounding model
  and the outward-rounding model (`OutwardModel`) are hypotheses. The same file
  proves that `Interval.lean`'s `RoundingModel` excludes binary64 with
  `nextafter` (`roundingModel_excludes_binary64`); `Interval.lean` itself is
  unchanged in this release.
- A new GitHub check, "Lean check", builds `SweepEndToEnd.lean` on `main` and
  fails on a hole. It does not build `BandedBackwardError.lean` or
  `HermitianInertia.lean`, and `Certkit.lean` does not import
  `SweepEndToEnd.lean`.

### Producer fix: 1×1 complex Hermitian operators

`certify_lambda_min_hermitian_temple_inertia` raised IndexError on a 1×1
operator. Producer-side only.

## 0.2.0 — 2026-09-05

The first pinnable release. Consumers should pin this rather than a git ref.

**Why 0.2.0 and not 0.1.0.** `0.1.0` was never tagged or published, and over
the repo's history it denoted several mutually incompatible trees — a producer
built against one `0.1.0` failed to import against another (see the `pad_claim`
note below). A version that has already meant more than one thing cannot be
made to mean one thing retroactively, so the first release consumers can
actually pin takes a new number.

### The integration contract is now decided and documented

`INTEGRATION.md`. certkit is consumed as a **protocol over files, not an
imported checker**: a producer emits a certificate and an operator, and the
checker runs out of process over those files, from a pinned release. A checker
running inside the producer's process shares its dependencies and conventions,
so a bug present on both sides cancels out precisely where the certificate is
supposed to catch it.

The rule for producers: **import what computes, never what judges.**
`certkit.interval`, `certkit.operators`, `certkit.schema` and
`certkit.producer.pad_claim` are fair game; `certkit.checker`, the `certify_*`
functions, and any private name are not.

### The trusted computing base is written down

`TCB.md` enumerates what a VERIFIED verdict actually rests on: IEEE-754 with
correctly-rounded operations, `math.nextafter` widening (Python cannot set the
FPU rounding mode), CPython plus three stdlib modules, and the
certificate-integrity primitives.

Two items in it are worth a consumer's attention. The content hash is BLAKE2b
at `digest_size=16` — a ~2⁶⁴ birthday bound, fine against corruption but thin
against an adversary who chooses certificate contents. And the Lean proofs,
while zero-`sorry`, prove the mathematics rather than this Python: the
theorem-to-function correspondence is hand-maintained, and
`sweep_backward_bound`'s runtime row-sum bookkeeping remains uncovered.

### A conformance suite consumers can run

`conformance/` ships twelve frozen certificates with expected verdicts — two
that must verify, ten that must abstain — covering a broken dependency, a
cycle, and a claim whose witness does not support it. `conformance/run.py`
imports nothing from certkit and invokes the checker as a subprocess, so it
runs against whatever release you pin without reproducing this repo's
environment:

```sh
python conformance/run.py --checker certkit
```

Run it in your CI. A `verified_*` case that abstains means the checker got
stricter or broke; an `abstain_*` case that verifies means it lost a safety
property.

### CI

The repo now has CI, which it did not before. Alongside the tests, one job
installs the checker with **no extras** and runs the conformance suite against
it, so `dependencies = []` — a load-bearing claim, since it is what lets a
consumer check a certificate on a bare interpreter — is enforced rather than
merely asserted. The matrix covers Python 3.9 and 3.13, the floor and ceiling
of `requires-python`; 3.9 was previously an untested claim.

### Breaking

- **`certkit.producer._pad` is now `pad_claim`** and is public. External
  producers must pad their claims: the checker re-derives in outward-rounded
  interval arithmetic, so its enclosure is strictly wider than an exact-float
  bound, and an unpadded claim is always refused as "tighter than the
  re-derived enclosure". This is calibration, not a soundness bug — see the
  README's "Writing a producer".

### Certificate format

`schema` is `certkit/1`. The compatibility policy is **strict refusal**: a
certificate whose schema is not exactly `certkit/1` is refused outright, with
no partial-coverage path in either direction. Partial verification of a
certificate the checker only half understands is a verdict nobody can act on.
The cost is that a schema bump is a coordinated release across every consumer.

### Checker routes available

Dense symmetric, banded, tridiagonal, generalized (`A`, `S`), complex
Hermitian, matrix-free Pauli-sum, and backward-error. `DENSE_LIMIT` is 256,
which reaches H4 scale; above it the matrix-free path applies and no gap
discharge is available. `MAX_DEPTH` bounds dependency chains at 8. In every
case the checker abstains rather than guessing.
