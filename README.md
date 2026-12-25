# certkit

A certificate format and an independent checker for numerical claims.

A solver emits `(claim, witness)`. The checker re-derives the claim from the
witness in rigorous interval arithmetic and returns **VERIFIED** or
**ABSTAIN**. It never reads the solver's own bound, never imports the solver,
and has no third-party dependencies. Solver quality becomes a coverage
question — *how often do we get an answer?* — instead of a soundness question
— *is the answer we got real?*

The first instantiation is a two-sided enclosure of the smallest eigenvalue of
a real symmetric operator, across dense, sparse, and matrix-free backends.

## The guarantee

> If `check()` returns VERIFIED, then the claim of kind `claim_kind` holds for
> the operator `operator_ref` or, when `metric_ref` is set, for the pencil
> `A x = λ S x` whose S is the operator `metric_ref`. For each kind:

| `claim_kind` | VERIFIED means |
| --- | --- |
| `lambda_min_enclosure` | the smallest eigenvalue of the operator lies in `[lo, hi]` |
| `lambda_min_enclosure`, `metric_ref` set | the smallest eigenvalue of the pencil lies in `[lo, hi]`; that is not the smallest eigenvalue of A |
| `lambda_min_upper_bound` | the smallest eigenvalue is at most `bound` |
| `spectrum_lower_bound` | every eigenvalue is at least `bound` |
| `spectrum_contains` | *some* eigenvalue lies in `[lo, hi]`, not necessarily the smallest |
| `eigenvalue_count_below` | exactly `count` eigenvalues lie strictly below `beta` |

`[lo, hi]` is the verdict's `enclosure`, and `bound` is both of its ends;
`count` and `beta` are in the certificate's claim. A true claim of any kind,
about any operator supplied, can verify. So `ok` alone does not say that the
smallest eigenvalue of *your* operator lies in `[lo, hi]`: check `claim_kind`,
`operator_ref` and `metric_ref` as well. `bundle_verdict(results, kind,
operator_ref=..., metric_ref=None)` does this for a bundle, and
`certkit check --require-kind KIND --operator-ref REF` does it on the command
line, where a pencil verdict is never the answer (`certkit-1vm`).

This holds regardless of what the producer did — even if the producer is buggy,
non-deterministic, or adversarial. It rests on four things:

1. **Interval arithmetic with outward rounding.** Python cannot set the FPU
   rounding mode, so each endpoint is widened by one ulp via `math.nextafter`
   after every operation. An IEEE op errs by at most half an ulp, so the
   enclosure is valid. Overflow degrades to a wide interval, not to nonsense.
   Fuzzed against exact `Fraction` arithmetic in `tests/test_interval.py`.
2. **A minimal witness.** The certificate carries the eigenvector estimate and
   the gap parameter and *nothing else*. It does not carry the producer's
   Rayleigh quotient or residual norm, so there is no untrusted number the
   checker could accidentally lean on.
3. **The gap parameter is discharged, not assumed.** Temple's inequality needs
   a separator `β` between λ₁ and λ₂. Asserting one you do not have is the
   classic way to publish a bound that is much too tight. The checker
   establishes it by interval LDLᵀ plus Sylvester's law of inertia: if exactly
   one eigenvalue lies below `β`, then `β ≤ λ₂`. If any pivot interval
   straddles zero, the inertia is undetermined and the checker abstains.
   This holds regardless of how `β` and the witness vector were obtained --
   in particular, a solver that only searched one symmetry sector of a
   larger operator (a Krylov method restricted to a particle-number or spin
   block, say) may hand the checker a `β` that only separates levels
   *within that sector*. The inertia count is taken over the whole operator
   the certificate references, not the sector, so a sector-local `β` that
   does not separate the true λ₁ from λ₂ simply fails the count and the
   checker abstains -- it cannot turn into a false enclosure. See
   `tests/test_sector_scope.py`.
4. **Content addressing.** The certificate is sealed with a BLAKE2b digest and
   references the operator by hash. Mutating either is detected. Floats are
   stored as C99 hex literals so nothing round-trips through decimal.

## Verdicts are two-valued

```
VERIFIED  the claim follows from the witness, under no assumptions
ABSTAIN   anything else, with a reason
```

There is no "probably fine" and no confidence score. ABSTAIN is not an error
condition — it is the correct output whenever a proof was not produced, and
callers are expected to treat it as *no answer*.

## Operators, not matrices

The checker never sees a matrix. It sees something it can apply to an interval
vector and read rows from:

| backend | encoding | notes |
| --- | --- | --- |
| dense | `dense_symmetric_real` | explicit rows, exact symmetry check |
| sparse | `sparse_csr_symmetric_real` | CSR; structure and symmetry validated |
| matrix-free | `pauli_sum_real` | qubit Hamiltonian of dimension 2^q, never built |
| dense, complex | `dense_hermitian_complex` | explicit `(re, im)` rows, exact Hermitian check |

A Pauli string acts on a basis state as a bit flip plus a phase, so `apply`
costs O(terms · 2^q) with no matrix anywhere. Strings are required to carry an
even number of `Y` factors — exactly the condition for the operator to be real,
and therefore symmetric.

Rows are handed to the checker as *intervals*, not floats. A Pauli-sum diagonal
entry is a sum of many coefficients and is not exactly representable, so a float
row would describe a slightly different operator than the certificate is about,
and an inertia count on the wrong matrix is the silent substitution this whole
design exists to prevent.

## Composition

A witness may discharge a hypothesis by referencing another certificate by
content hash, and `check_bundle` resolves those references.

```
$ certkit produce --n 8 --seed 5 --rule temple_ref --out b1
$ certkit check b1/certificate.json b1/operator.json
  blake2b16:bf513971a5   VERIFIED  eigenvalue_count_below via inertia
  blake2b16:bfb5d501a7   VERIFIED  lambda_min_enclosure via temple_ref  [...]  <- 1 dep(s)
```

Two things this buys.

**A rule stops caring how its hypothesis was established.** `temple_ref` needs
an eigenvalue count, not a particular way of counting. A future Sturm-sequence
counter for banded operators becomes a new certificate, not an edit to the
Temple code.

**Derivation nodes carry no arithmetic.** The `combine` rule sandwiches a
`spectrum_lower_bound` and a `lambda_min_upper_bound` into an enclosure and does
nothing else. Its two halves are separately reusable — the Gershgorin floor does
not depend on the trial vector at all.

A dependency that abstains makes every dependent abstain; there is no partial
credit. `examples/composition_demo.py` corrupts a count certificate and shows
the Temple node, whose own arithmetic is untouched and still correct, stop
answering:

```
ABSTAIN   claimed 2 eigenvalues below beta, re-derived 1
ABSTAIN   dependency: ... did not verify: claimed 2 eigenvalues below beta, re-derived 1
```

Cycles get a check in the traversal, but the real defence is structural: a
certificate's hash covers the references inside it, so building a cycle would
require finding a hash fixed point. References also carry no authority of their
own — a dependency must prove the right claim kind, about the same operator, at
the same `beta`, or it is refused before it is even re-derived.

## Two sound routes, one tradeoff

```
temple_inertia       tight; needs a spectral gap and an O(n^3) factorisation
temple_ref           the same, with the gap discharged by a referenced certificate
sturm                exactly `count` eigenvalues below `beta`, via banded LDL^T
sturm_be             the same claim, via backward error with a runtime bound
gershgorin_rayleigh  loose; needs no gap at all, and is fully matrix-free
gen_gershgorin_rayleigh  the pencil A x = lambda S x; needs S provably PD
hermitian_gershgorin_rayleigh  gershgorin_rayleigh's complex Hermitian analogue
hermitian_temple_inertia  temple_inertia's complex Hermitian analogue; interval LDL^H
combine              a derivation node: two one-sided bounds, no arithmetic
gershgorin           every eigenvalue is at least `bound`; witness-free
rayleigh             lambda_min is at most `bound`, from a trial vector
inertia              exactly `count` eigenvalues below `beta`; witness-free
residual             unconditional, but claims only that *some* eigenvalue is here
```

`python examples/matrixfree_demo.py`, transverse-field Ising at h = J = 1:

```
 qubits    dim                 route       width   sound
      4     16        temple_inertia    4.17e-14     yes
      4     16   gershgorin_rayleigh    2.24e+00     yes
      6     64        temple_inertia    1.83e-13     yes
      6     64   gershgorin_rayleigh    3.70e+00     yes
      8    256        temple_inertia  no gap route      --
      8    256   gershgorin_rayleigh    5.16e+00     yes
     11   2048        temple_inertia  no gap route      --
     11   2048   gershgorin_rayleigh    7.35e+00     yes
```

At 2048 dimensions the Hamiltonian is never built; the checker only applies it
and reads its rows, straight from the Pauli terms. Where the tight route stops
applying it *says so* rather than degrading, and the loose route reports its
width rather than hiding it in a confidence score.

## The generalized eigenproblem

Real quantum chemistry carries an overlap matrix S: the problem is
`A x = lambda S x`, not `A x = lambda x`. `gen_gershgorin_rayleigh` extends
`gershgorin_rayleigh` to this pencil. The claim carries a second operator
reference, `metric_ref`, alongside the usual `operator_ref`; the rule
abstains if S is missing, dimension-mismatched, or swapped for a different S
after the fact — `metric_ref` is a content hash exactly like `operator_ref`,
so tampering with it is caught the same way.

The bound: for S symmetric, `T := S^{-1} A` is self-adjoint in the S-inner
product `<u, v>_S = u^T S v`, and its eigenvalues are exactly the
generalized eigenvalues (`Tv = lambda v` iff `A v = lambda S v`), so the
ordinary Rayleigh-Ritz bound applies in that inner product space: for any
nonzero witness x,

    lambda_min(A, S) <= (x'Ax) / (x'Sx)

For the lower bound: `(x'Ax)/(x'Sx) = a/s`, where a and s are the real
numbers with `x'Ax = a*||x||^2` and `x'Sx = s*||x||^2` — both lie in their
own operator's Gershgorin-enclosed spectrum, so the ratio lies in the
interval quotient of the two Gershgorin enclosures, for *every* nonzero x,
including the one that minimizes the generalized Rayleigh quotient. S = I
collapses this back to `gershgorin_rayleigh` exactly, since dividing by the
degenerate interval [1, 1] is a no-op.

The verdict says which problem it answers. `metric_ref` is set only on a
pencil verdict, which prints as `... of the pencil (A, S), metric_ref ...`,
because λ_min(A, S) is not λ_min(A). `bundle_verdict` returns a pencil verdict
only to a caller who passes that `metric_ref`. `certkit check` takes one
operator file, so the only pencil it could verify is S = A, whose eigenvalues
are all 1: a true claim that reads as λ_min(A). It abstains on every pencil
verdict instead (`certkit-1vm`).

S's positive-definiteness is never assumed: the rule proceeds only once
Gershgorin proves S's own spectrum is strictly positive, and abstains
otherwise. A real positive-definite S with too little diagonal dominance for
Gershgorin to see it (a 1D-Laplacian-like stencil, say) is a legitimate
abstention, not a bug —
`test_abstains_when_s_positive_definiteness_is_not_provable_by_gershgorin` in
`tests/test_generalized.py` pins that case down, alongside an exact-oracle
test against a diagonal pencil (`Fraction` arithmetic, zero rounding in the
ground truth) and the usual tamper/missing-reference adversarial cases.

## Complex Hermitian operators

Everything above is real symmetric. A complex Hermitian operator (`A = A^H`,
i.e. `a_ij = conj(a_ji)`) needs its own interval type — a real `Iv` pair
can't enclose a complex number — and its own symmetry check, since "equal"
now means "equal after conjugation" off the diagonal, and "exactly real" on
it.

`CIv` (in `interval.py`) is an axis-aligned rectangle `re + i*im`, built
entirely from `Iv`'s already-sound real operations, so it inherits their
soundness rather than re-deriving it. `dense_hermitian_complex` stores
explicit `(re, im)` rows and checks Hermitian-ness exactly: every diagonal
entry must have a zero imaginary part, and every off-diagonal pair
`(a_ij, a_ji)` must be exact conjugates — not close, equal, the same way
`dense_symmetric_real` demands `a_ij == a_ji` exactly rather than "close
enough".

`hermitian_gershgorin_rayleigh` is `gershgorin_rayleigh`'s complex analogue,
matrix-free like its real counterpart:

- **Upper bound**: the Hermitian Rayleigh quotient `mu(x) = Re<x|Ax>/<x|x>`,
  with `<u|v> := sum_i conj(u_i) v_i`. Rayleigh-Ritz for self-adjoint
  operators holds in this inner product exactly as it does in the real
  Euclidean one — real-symmetric is the special case of Hermitian with a
  zero imaginary part throughout. `<x|Ax>` is provably real whenever `A` is
  Hermitian (`conj(<x|Ax>) = <Ax|x> = x^H A^H x = x^H A x = <x|Ax>`), so its
  real part alone, `.re` of the `CIv` `cdot` returns, is the quantity in play.
- **Lower bound**: Gershgorin, generalized by replacing the row's absolute-value
  sum with a modulus sum (`CIv.mag_ub`). Hermitian diagonal entries and
  eigenvalues are both exactly real, so "the smallest disc's left endpoint is
  a sound global floor" transfers verbatim from the real case.

`hermitian_temple_inertia` is `temple_inertia`'s complex analogue: an interval
LDL^H factorisation of `A - beta*I` over `CIv`, counting sign-determined
pivots via Sylvester's law of inertia for Hermitian congruence (the same
theorem `count_eigenvalues_below`'s docstring invokes, with an invertible
complex `L` in place of a real one). The one new primitive it needed,
`CIv.scale(r: Iv)` (multiplication by a *real* interval scalar), is the
real-scalar sibling of the `CIv.__truediv__` restriction to real divisors
that already existed. Each diagonal pivot is built entirely from real `Iv`
arithmetic — the off-diagonal magnitude term is `sqnorm`, proven nonnegative
by the same sum-of-squares argument the rest of the codebase already relies
on, not from an imaginary part that happens to round to an interval
containing zero — so a pivot's sign is exactly as well-determined as any real
pivot in `count_eigenvalues_below`. `beta` is discharged the same way
`temple_inertia` discharges it: inline, by counting exactly one eigenvalue
below it on the *full* operator, never trusted from the witness. It is
gated by `DENSE_LIMIT` exactly like the real dense backend
(`dense_hermitian_complex.interval_rows()`), and it is `dense_hermitian_complex`'s
only other registered rule alongside `hermitian_gershgorin_rayleigh`. A rule
built for one arithmetic type invoked against the other operator kind —
either complex rule against a real operator, or any real rule against a
complex one — abstains cleanly rather than crashing on the type mismatch;
see the dispatch guard in `checker.py` and `tests/test_complex_hermitian.py`
/ `tests/test_complex_temple_inertia.py`.

## Counting without a dense factorisation

`temple_ref` needs an eigenvalue count, and there are now three rules that prove
one:

```
inertia    full interval LDL^T                       O(n^3), dense only
sturm      interval LDL^T that stays inside the band O(n b^2)
sturm_be   float sweep + a runtime backward bound    O(n b^2), any bandwidth
```

The first two track a forward enclosure of every pivot. The Sturm recurrence
divides by the previous pivot, so that enclosure is amplified at each step, and
a 1D Laplacian — whose ground-state gap shrinks like 1/n² — defeats both by
n ≈ 40.

`sturm_be` stops tracking the pivots. It runs the recurrence in plain floating
point, which makes the computed sequence the *exact* pivot sequence of a nearby
matrix within the same band; Sylvester's law then applies to that matrix with no
error term, and Weyl's inequality carries the conclusion back. Two bracketing
sweeps at β ± δ pin the count for the operator itself, or the rule abstains
because an eigenvalue sits too close to β to separate.

For a tridiagonal operator, δ is a small number of per-operation IEEE-754
rounding budgets (`ETA`, `GAMMA`) applied to the entries — a tridiagonal pivot
depends on exactly one previous column, so "how many roundings compose here" has
one clean, hand-countable answer (`backward_error.sweep`). Past bandwidth 1 that
count no longer has a bandwidth-independent form: a pivot of bandwidth `b`
depends on up to `b` earlier columns, each contributing a term built from an
already-rounded division. Rather than re-deriving a symbolic budget for each `b`
by hand, `backward_error.sweep_banded` instead reconstructs `L D Lᵀ` from the
actual computed float `L`, `D` and audits the residual against the true entries
with `Iv` directly — rigorous regardless of how many roundings occurred, because
it leans only on `Iv`'s own soundness plus Sylvester and Weyl, not on an
assumed rounding model.

**No constant is transcribed, either way.** The classical form of this argument
(Kahan 1966; Demmel, Dhillon and Ren for the IEEE correctness proof) ends in a
symbolic bound with a small constant — and a constant copied out of a paper is
exactly the kind of trust the rest of this kit refuses, because getting it
slightly wrong yields a confident wrong answer rather than an abstention. So δ is
bounded from the entries of the matrix in front of the checker, in
outward-rounded interval arithmetic, for both the tridiagonal and the banded
route. Weaker than the sharp constant, and answerable without believing anyone.
`test_delta_is_measured_not_assumed` scales the operator by 10⁶ and checks that
δ scales with it; `test_delta_is_measured_not_assumed_banded` is the same check
past bandwidth 1.

```
      n         gap    sturm (interval)    sturm_be (backward)
     30    3.07e-02             count=1                count=1
     40    1.76e-02             abstain                count=1
    200    7.33e-04             abstain                count=1
   2000    7.39e-06             abstain                count=1
  20000    7.40e-08             abstain                count=1
```

The same shape holds past bandwidth 1. On `L²` (`L` the 1D Laplacian above),
pentadiagonal (bandwidth 2) with a closed-form spectrum `(2 - 2cos(kπ/(n+1)))²`:

```
      n         gap    sturm (banded, interval)    sturm_be (banded)
     20    7.40e-03                     abstain               count=1
     40    5.15e-04                     abstain               count=1
    200    8.95e-07                     abstain               count=1
   1000    1.46e-09                     abstain               count=1
   2000    9.11e-11                     abstain               count=1
  10000    1.46e-13                     abstain               abstain
```

The forward banded route gives up even earlier here than in the tridiagonal
case (by n ≈ 20, not n ≈ 40) — squaring the Laplacian doubles the amplification
the LDLᵀ recurrence accumulates per step. `sturm_be` reaches four orders of
magnitude further in n before the entries themselves (now O(16), not O(2), from
the squaring) push its own δ up to where it, too, must abstain at n = 10000.
That final row is the honest boundary, not a gap in the measurement: unlike the
tridiagonal case, this route does not reach arbitrarily far for this operator.

`python examples/banded_demo.py`, discrete 1D Schrödinger operator with a
harmonic well:

```
      n     dense (inertia)   certified bound       width      s
    100            verified          verified    3.47e-15    0.0
    400         n too large          verified    7.76e-15    0.0
   1000         n too large          verified    1.64e-14    0.0
   4000         n too large          verified    5.95e-14    0.2
  10000         n too large          verified    1.46e-13    0.4
 100000         n too large          verified    1.44e-12    4.7
```

(Widths at 1000-10000 used to be 1.79e-08, 1.01e-01, and 1.63e+00 — a
matrix-free Lanczos ground state that had not converged, turned by Temple into
a wide-but-sound enclosure. `certkit-8q0`: for a tridiagonal encoding, the
producer now reaches for LAPACK's tridiagonal eigensolver
(`scipy.linalg.eigh_tridiagonal`, O(n), no dense materialisation) instead of a
few hundred Lanczos steps, so the residual — and the certified width — drops
to machine precision instead of O(1). A banded operator of bandwidth 2 to
`MAX_BANDWIDTH` now gets the same treatment from `producer_banded`; see
"Known limits".)

`test_one_temple_certificate_three_counting_rules` is the composition bet cashed
in: one Temple certificate, identical in every field but `gap_ref`, verified
against all three counting rules. They share no code path beyond the interval
primitives, and the Temple rule has never been edited to accommodate any of them.

### Checked against an oracle with no rounding

At n = 400 the certified enclosure is narrower than LAPACK's own backward error,
so `numpy.linalg.eigvalsh` lands *outside* it. Bisecting on an exact rational
Sturm count — the diagonal entries are doubles and hence exact rationals, so
`Fraction` has no error term at all — settles who is right:

```
  exact lambda_1        0.04459600719794282
  certified enclosure   [0.044596007197938485, 0.044596007197946264]
  numpy.linalg.eigvalsh 0.04459600719795035
  exact value inside the certified enclosure: True
  LAPACK inside the certified enclosure:      False
```

That is the case for having a checker, in one table.

## Quickstart

```bash
python -m certkit.cli produce --n 10 --seed 3 --out out         # dense, tight route
python -m certkit.cli produce --tfim 11 --rule gershgorin_rayleigh --out ham
python -m certkit.cli check out/certificate.json out/operator.json -v \
    --require-kind lambda_min_enclosure
```

```
VERIFIED  lambda_min_enclosure via temple_inertia  [-3.095316431033709, -3.0953164248430762]
  re-derived: [-3.0953164279384016, -3.095316427938384]
```

The re-derived interval is *tighter* than the claim — the producer padded, and
the checker accepted a claim its own reasoning implies. A claim tighter than the
re-derivation is rejected.

```python
from certkit.checker import check
from certkit.producer import certify_lambda_min, tfim_hamiltonian

verdict = check(*certify_lambda_min(tfim_hamiltonian(6)))
if verdict.ok and verdict.claim_kind == "lambda_min_enclosure" and verdict.metric_ref is None:
    lo, hi = verdict.enclosure  # the smallest eigenvalue lies in [lo, hi]
```

## Writing a producer

The checker never trusts a bound the producer computed — it re-derives every
claim itself, from the witness and the operator, in outward-rounded interval
arithmetic. That re-derivation accumulates roughly `n` ulps across a dot
product of length `n`, so its enclosure is *strictly wider* than any
exact-float bound an external producer computes. Ship a bound unpadded and the
checker will refuse it as "tighter than the re-derived enclosure" — that is
correct behavior on the checker's part, not a soundness failure, but it is the
first thing any new producer trips over.

`certkit.producer.pad_claim(value, rel, n, spread)` is the convention every
`certify_*` function in this repo uses to stay ahead of that widening:

```python
from certkit.producer import pad_claim

pad = pad_claim(mu, slack, n, mu - lower)
lo, hi = lower - pad, mu + pad
```

It combines a fixed relative slack (`rel`) with a term that scales with
problem size (`n`) and with how far the estimate already sits from the bound
being padded (`spread`). Over-padding only ever costs coverage — it can never
make a false claim look verified — so when in doubt, round the pad up.
External producers emitting certificates for this checker should pad their
own claims the same way, either by calling `pad_claim` directly or by
reproducing its formula.

### Never transcribe a bound onto a different vector

The witness format is real-only. A producer whose own solver works with
complex vectors — a real-time Krylov solver on a real symmetric Hamiltonian,
say — has to reduce a complex estimate `psi0` to a real witness before it can
emit a certificate at all. `H` real symmetric means its ground state can be
chosen real, and both `Re(psi0)` and `Im(psi0)` are individually valid real
vectors to try — but they are *different* vectors from `psi0` and from each
other, each with its own Rayleigh quotient. Computing mu, the residual, and
the resulting bound from `psi0` and then shipping a certificate whose witness
field carries `Re(psi0)` submits a bracket that is a true statement about a
vector the certificate doesn't actually carry. The checker recomputes mu and
the residual from whatever vector is in the witness field — never from
anything the producer claims about a different one — so the mismatched claim
is refused, correctly, as "claimed interval is tighter than the re-derived
enclosure" (never a false VERIFIED; see `tests/test_complex_witness_transcription.py`,
certkit-bz5). The fix is to recompute the bracket on the exact vector being
shipped, not the one it was derived from:

```python
from certkit.producer import certify_lambda_min_from_witness

cert, op = certify_lambda_min_from_witness(operator, psi0.real)
```

`certify_lambda_min_from_witness` takes an externally-supplied witness vector
and derives mu, the residual, and the lower bound from it directly — the same
computation `certify_lambda_min` runs on the vector it finds internally, just
parameterised over a caller-supplied one instead. There is no code path
through it by which a number computed against a different vector could enter
the certificate. A producer with its own witness (in this repo or outside it)
should call this instead of hand-assembling a certificate around numbers
computed elsewhere.

## What the coverage sweep shows

`python examples/coverage_sweep.py`, n = 12, 40 matrices per gap:

```
       gap   verified    median width   unsound
     1e+00      40/40       1.887e-14         0
     1e-04      40/40       2.243e-14         0
     1e-08      40/40       2.187e-14         0
     1e-10      36/40       2.376e-14         0
     1e-12      17/40       2.220e-14         0
     1e-14       0/40              --         0
```

Coverage falls to zero as the spectral gap closes; the unsound column stays at
zero throughout. The kit stops answering before it starts lying. That shape —
graceful loss of coverage, never loss of soundness — is the property the whole
design exists to produce.

## Layout

```
certkit/interval.py   rigorous interval arithmetic          TRUSTED
certkit/schema.py     exact encoding, content addressing    TRUSTED
certkit/operators.py  dense / sparse / matrix-free backends TRUSTED
certkit/banded.py     banded LDL^T / Sturm counting          TRUSTED
certkit/backward_error.py  float sweep + runtime delta       TRUSTED
certkit/checker.py    re-derivation and verdicts            TRUSTED
certkit/producer.py   numpy/scipy, Lanczos + LAPACK, emits witnesses  untrusted
certkit/producer_banded.py  count-guided banded ground state, Lanczos fallback  untrusted
lean/Certkit/         soundness obligations in Lean 4       9 of 9 proved
tests/                271 tests: fuzz, backends, composition, counting, adversarial, boundary
```

The trust boundary is enforced mechanically, not by comment.
`tests/test_trust_boundary.py` parses the trusted modules' imports, rejects any
third-party or producer import, and runs the checker in a subprocess where numpy
is unimportable. If someone later reuses a producer-computed Rayleigh quotient
to "save a matvec", the suite fails.

## Adversarial coverage

`tests/test_tamper.py` encodes lies a producer could tell, each of which must
abstain: a shrunk enclosure, a shifted enclosure, an unsealed mutation, a
perturbed witness vector, a substituted operator, a tampered matrix entry, a
non-symmetric operator, a rule/claim mismatch, and — the interesting one — an
inflated `β` that claims a spectral gap the matrix does not have.

`tests/test_hostile_json.py` feeds the checker JSON that no producer would
emit: a lone UTF-16 surrogate, a list where a rule name belongs, a hex float
of 2^1024, and nesting 100,000 deep. `check()`, `check_bundle()` and the CLI
must all return ABSTAIN rather than raise. The CLI's exit status 2 is kept
for usage, IO and internal errors, so a crash never reads as a refusal
(`certkit-3zr`).

`tests/test_verdict_scope.py` covers true claims that answer the wrong
question: a claim of another kind, a pencil with S = A, a `metric_ref` that its
rule never reads, and a bundle whose tightest VERIFIED is about S rather than
the pencil the caller asked about (`certkit-1vm`).

Note that the operator reference binds the *encoding*, not the abstract
operator: a CSR and a dense encoding of the same matrix have different refs and
do not interchange. Deliberate. A value-based reference would require
canonicalising every backend into one representation, which is exactly the sort
of trusted preprocessing this design refuses.

## The Lean side

`lean/Certkit/Soundness.lean` states nine soundness obligations against
mathlib4 and compiles clean against the pinned mathlib. All nine are real,
zero-`sorry` proofs: Rayleigh–Ritz (`rayleigh_ritz_min`), Sylvester inertia
(`inertia_count_below`), Gershgorin (`gershgorin_lower`), Temple's lower
bound (`temple_lower`), the Weyl shift (`weyl_shift`), the residual-encloses
claim (`residual_encloses_some_eigenvalue`), the backward-error sweep bound
(`sweep_backward_bound`), the general Hermitian operator-norm fact
(`l2_opNorm_le_rowSum_of_isHermitian`), and the per-row bound
(`sweep_row_bound`) that together close the gap `sweep_backward_bound`'s own
doc comment used to name as the last open link — that the row-sums
`backward_error.sweep` accumulates at runtime actually dominate the L2
operator norm `weyl_shift` is stated against. Every theorem compiling with no
`sorry` is a fact about this file, not the same claim as "the checker is
proved sound end-to-end" — that also requires the Python side to actually
implement what each theorem states, and requires `lake build Certkit` to
succeed for the project as a whole. The interval-arithmetic layer is a
separate obligation, formalised and proved with zero `sorry` in
`Interval.lean`.

## Known limits

- **The producer's eigenvector was the binding constraint past n ≈ 10⁴ for
  tridiagonal operators; it no longer is, up to at least n = 10⁵.** A Lanczos
  vector that had not converged used to yield a large residual, and Temple
  turned that into a wide-but-sound enclosure. For an operator the producer
  recognises as tridiagonal (as `schrodinger_1d` is), `_ground_state` now
  calls `scipy.linalg.eigh_tridiagonal` — LAPACK's MRRR algorithm, O(n), no
  dense materialisation — instead of a few hundred matrix-free Lanczos steps,
  and the certified width on the Schrödinger fixture drops from 1.63 at
  n = 10⁴ to 1.46e-13, and reaches 1.44e-12 at n = 10⁵ (`certkit-8q0`,
  `test_ground_state_eigenvector_is_no_longer_the_binding_constraint`). This
  was scoped to operators the producer can recognise as tridiagonal from their
  own encoding.
- **Banded operators of bandwidth 2 to `MAX_BANDWIDTH` were the next place the
  producer, not the checker, was the limit; `producer_banded` closes it.**
  `sturm_be` could already count there, but the producer handed it three
  passes of 120-step Lanczos and a β taken as the midpoint of two Ritz
  values: an unconverged vector at large n, or a converged vector with dozens
  of eigenvalues below β. On 38 banded test operators (pentadiagonal
  Schrödinger to n = 10⁵, `L²` to n = 2000, 2D strips of bandwidth 8 to 64,
  24 disordered bands) the checker verified 4, two of them with a width below
  1e-9. The producer now locates λ₁ and λ₂ by the float Sturm count itself --
  the recurrence `sweep_banded` audits, run at many shifts per pass -- then
  runs inverse iteration just below λ₁ and picks β by the same count: all 38
  verify, with widths of 2e-12 or less, at a producer cost of the order of
  one check. It needs numpy only, so it is also the tridiagonal route when
  scipy is absent. `tests/test_producer_banded.py` pins a subset. Measured
  on one machine, on synthetic families; no banded operator from a real
  workload was available.
- **Operators with no band to factor (a Pauli sum too large to materialise, a
  CSR wider than `MAX_BANDWIDTH`) still go through matrix-free Lanczos**, now
  run to a residual test with thick restarts instead of a fixed three passes.
  The old driver restarted from its own converged answer and could lose it (a
  Ritz value below the true λ₁). On these operators the solver was not what
  limited the result in any case measured: the Rayleigh ceiling matched the
  exact energy to 1e-13 on 60 Pauli-sum operators, and the width is the
  Gershgorin floor's (see the Pauli-sum entry below).
- `sturm_be` handles any bandwidth up to `MAX_BANDWIDTH` (certkit-4ue), and still
  needs exactly represented entries. A Pauli sum's diagonal is a sum of
  coefficients, so there is no single matrix the float recurrence would be
  running on; the rule refuses rather than picking one.
- A producer that only explores one symmetry sector of a larger operator --
  rather than the whole thing, as `certkit.producer` always does -- will
  abstain more often, not less: its `β` verifies only when that sector
  happens to hold the true ground state. That is a coverage cost the
  producer pays, never a soundness gap the checker has (certkit-487).
- The forward-enclosure routes (`inertia`, `sturm`) still track a compounding
  enclosure and still abstain rather than rounding a pivot to a sign. `sturm_be`
  is no longer limited to bandwidth 1 (certkit-4ue) and, measured on the `L²`
  example above, reaches orders of magnitude further before it too must abstain
  — but "further" is not "unconditional": for a fixed operator, a wide enough
  band and a tight enough gap eventually push its own runtime-measured δ past
  what the bracketing sweeps can resolve, same as the tridiagonal case.
- **The checker is pure Python, and that cost is concentrated in `Iv` itself,
  not in the code that calls it (`certkit-ryd`).** `sturm`'s O(n b²) forward
  route is the one to worry about: cProfile on `count_eigenvalues_below_banded`
  (n=2000, b=64, no zero-crossing pivots) puts ~85% of wall time inside
  `Iv.__mul__` / `Iv._widen` / `Iv.__init__` (frozen-dataclass construction,
  NaN/ordering validation, two `math.nextafter` calls per op) — `banded.py`'s
  own dict-based pivot bookkeeping is ~4%. Measured wall-clock (CPython 3.12,
  no third-party packages, `sandbox-handoffs/certkit-ryd-bench.py`), all with
  β chosen so no pivot straddles zero: b=1 (tridiagonal) reaches n=200,000 in
  0.84s; b=16 reaches n=20,000 in 4.7s; b=64 (`MAX_BANDWIDTH`) reaches
  n=10,000 in 34s, and the measured O(n) scaling at fixed b puts n=200,000 at
  ~11 minutes. So a bandwidth around 19–20 is where n=200,000 crosses the
  original "60 seconds" estimate — badly optimistic for `MAX_BANDWIDTH=64`,
  badly pessimistic for tridiagonal, where `sturm_be` (plain floats in the hot
  loop, O(1) `Iv` work per row for the error bound) is the practical route
  anyway and takes 2.1s at n=200,000. Not fixed, and `interval.py` was not
  touched to chase it: the only levers that would move the ~85% figure are a
  compiled hot loop — the trust-boundary-widening move this bead's own
  description already declines — or edits to `interval.py`'s representation
  or validation, and that file is one of the two (`certkit-jcb`) still waiting
  on an independent human review of its derivations that has not happened;
  adding unreviewed performance-motivated changes to it before that review is
  the wrong order of operations. This is a measured ceiling on how far
  pure-Python `Iv` arithmetic goes, not an oversight.
- `DENSE_LIMIT = 256` — interval LDLᵀ is cubic in pure Python, so above that
  the tight route declines rather than running for an hour. Raised from 160
  (certkit-l7r): this was measured to be a runtime cap, not a soundness cap
  (certkit-ph1 session 7) — 256 was chosen because it is exactly what an
  8-qubit (n=256) JW-two-body-shaped Pauli sum needs, at a measured ~4.8s and
  ~9MB (traced) / ~47MB (peak RSS) per beta, ~50s for a 12-beta sweep. Not
  raised further: n=512 was not re-measured and should not be assumed to cost
  the same, and the coverage-cliff investigation below found the tight route's
  reach past a few hundred dimensions genuinely exhausted, not merely
  under-tuned.
- **Large matrix-free Pauli-sum operators past `DENSE_LIMIT` have no
  Temple-quality route.** The inertia route needs the dense O(n³) LDLᵀ; the
  banded route needs bounded bandwidth, which a Pauli sum never has (a single
  term on qubit *k* puts a nonzero at column 2ᵏ). That leaves Gershgorin,
  whose width grows with the operator — 100–1600× chemical accuracy on
  N2-scale Hamiltonians (n=4096, still far past `DENSE_LIMIT`). H4-scale
  (n=256, 8 qubits) now fits under the raised `DENSE_LIMIT` and gets the same
  dense inertia route as everything else — a certified width of ~10⁻¹⁴ against
  a 1.6 mHa chemical-accuracy bar, roughly eleven orders of magnitude tighter
  than required (certkit-l7r). Six investigation sessions (`certkit-ph1`,
  `sandbox-handoffs/certkit-ph1.md`) ruled out every matrix-free counting rule
  proposed for the sizes that remain past `DENSE_LIMIT`: the whole
  matvec-oracle family by an adversarial lower bound, and term-count / FEAST /
  fill-reducing LDLᵀ by direct computation. Every enclosure certkit does
  return stays sound; this is a coverage ceiling, not a soundness gap.
- Gershgorin is weak on operators with large off-diagonal mass. It is a floor,
  not a good bound.

## Where this connects

- **Krylov solver.** Its two-sided energy bounds are currently trusted because
  the code says so — the same posture that let it return physically impossible
  energies. Emitting a certificate makes them externally auditable, and the
  matrix-free path is the one that matters there. **Done, and recorded:**
  `examples/sample/h2_sto3g_{certificate,operator}.json` is a real one. See below.

### A certificate from outside this repo

The only producer in this repo is the synthetic one written alongside the
checker, which makes it a poor test of the format: an author who writes both
sides can accidentally agree with themselves. `examples/sample/h2_sto3g_*.json`
is not that. It was produced by a `QuantumKrylovSolver` (QKSD) in a separate
project, from a pyscf-built H₂/sto-3g Hamiltonian at R = 0.74 Å, Jordan-Wigner
mapped to 4 qubits — a `pauli_sum_real` operator of 15 terms, dimension 16.

```
$ python -m certkit.cli check examples/sample/h2_sto3g_certificate.json \
                              examples/sample/h2_sto3g_operator.json
VERIFIED  lambda_min_enclosure via temple_inertia  [-1.8523881754220277, -1.8523881717171415]
```

The two JSON files are self-contained: checking them needs neither the
producing project nor pyscf, qiskit, or numpy. That is the point of the format,
and `tests/test_krylov_certificate.py` pins it. Reproducing the certificate is a
different matter and does need that project — which is the asymmetry the whole
kit is built on. A certificate is cheap to check and expensive to produce.

Note the operator is a Pauli sum, not CSR. Materialising those 15 terms into a
sparse matrix sums each entry in floating point, so `(i,j)` and `(j,i)`
accumulate in different orders; at H₄ scale the result is asymmetric by 8.3e-17
and the checker refuses it, correctly.
- **Robot abstention layer.** M0–M3 build an interval substrate, IBP/CROWN
  bounds, and a branch-and-bound discrepancy certifier. Those produce a trusted
  ε; routing them through this format produces a *checkable* ε, and the
  branch-and-bound search becomes a witness generator, and each subproblem bound
  becomes a referenced certificate rather than an internal number.
- **Math knowledge graph.** Shares the Lean 4 / mathlib toolchain, and gets the
  same decision rule: no certificate, no answer.

## Not done yet

- A Lean formalization of the complex-Hermitian tight route's soundness
  obligations (interval LDL^H reconstruction correctness, Sylvester's law of
  inertia for Hermitian congruence) — `hermitian_temple_inertia` is
  implemented and tested (`tests/test_complex_temple_inertia.py`) but, unlike
  the real `temple_inertia`/`sturm` routes, has no Lean counterpart yet; see
  "Complex Hermitian operators" above.
- `certkit-sp1` closed the Lean gap for the banded backward-error route's
  real-number claims (`BandedBackwardError.lean`: `LDL^T` reconstruction
  formula correctness and row-sum coverage, generalizing `sweep_row_bound`
  from bandwidth 1 to general bandwidth). Not covered, by that bead's own
  scoping and consistent with `sweep_row_bound` itself: whether
  `sweep_banded`'s `Iv`-arithmetic loop, in whatever order it visits pairs,
  computes an outward-rounded enclosure of that real-number sum, and whether
  `lmat`'s eviction has already discarded an entry the sum needs before it is
  read — both are Python-loop-faithfulness claims, stay covered by
  `REVIEW-dyi.md`'s human/empirical review and `tests/test_backward.py`'s
  banded section, not by a Lean theorem.

## Closed: no fourth counting rule

The counting-rule line is finished. This section is its stop-work note
(portfolio-023), so the question does not get reopened by accident. Three
rules prove the same gap, and `test_one_temple_certificate_three_counting_rules`
verifies one Temple certificate, unchanged but for `gap_ref`, against each:

- `inertia`: dense interval LDLᵀ and Sylvester's law of inertia, up to
  `DENSE_LIMIT`.
- `sturm`: a Sturm count that stays inside the band.
- `sturm_be`: the banded factorisation with a runtime-measured backward-error
  bound in place of enclosure.

A fourth rule that works matrix-free is what would let a large Pauli
Hamiltonian use `temple_ref` instead of falling back to Gershgorin (see
"Known limits"). It will not be built:

- Six sessions (`certkit-ph1`, `sandbox-handoffs/certkit-ph1.md`) ruled out
  every concretely named candidate for the sizes past `DENSE_LIMIT`: the
  matvec-oracle family by an adversarial lower bound, and term-count, FEAST
  and fill-reducing sparse LDLᵀ by direct computation.
- `certkit-k2j` (`sandbox-handoffs/certkit-k2j.md`) closed certified
  tensor-network/MPO methods: for the general `PauliSumReal` class the
  question is QMA-hard (Kempe–Kitaev–Regev; Cubitt–Montanaro), and its
  measurements over `q=8..14` showed volume-law entanglement growth.
- The portfolio's freeze plan (C3) funds no counting-rule spike unless both
  current bets fail.

Reopen only with a candidate that none of the above already excludes.
