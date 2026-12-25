"""The producer on banded operators of bandwidth > 1, and its Lanczos fallback.

`sturm_be` can count eigenvalues of a banded operator far past DENSE_LIMIT, but
until `producer_banded` the producer could not hand it a usable certificate
there: an unconverged Lanczos vector, or a converged one with a gap parameter
that had dozens of eigenvalues below it. Every end-to-end test here goes
through the real checker. A docstring that starts "Before:" records what the
same case did before the change; the remaining cases are guards.
"""

from __future__ import annotations

import numpy as np
import pytest

from certkit import producer as P
from certkit import producer_banded as B
from certkit.checker import bundle_verdict, check_bundle
from certkit.operators import encode_csr, encode_pauli, operator_ref


# -- fixtures: lower-band arrays, ab[k, i] = A[i + k, i] --------------------
def csr_from_band(ab: np.ndarray) -> dict:
    n, b = ab.shape[1], ab.shape[0] - 1
    indptr, indices, data = [0], [], []
    for i in range(n):
        for j in range(max(0, i - b), min(n, i + b + 1)):
            v = float(ab[abs(i - j), min(i, j)])
            if v != 0.0 or i == j:
                indices.append(j)
                data.append(v)
        indptr.append(len(indices))
    return encode_csr(n, indptr, indices, data)


def dense_from_band(ab: np.ndarray) -> np.ndarray:
    n = ab.shape[1]
    a = np.zeros((n, n))
    for k in range(ab.shape[0]):
        i = np.arange(n - k)
        a[i + k, i] = ab[k, : n - k]
        a[i, i + k] = ab[k, : n - k]
    return a


def pentadiagonal_schrodinger(n: int, well: float = 0.002) -> np.ndarray:
    """4th-order finite-difference 1D Schrodinger operator plus a harmonic well."""
    i = np.arange(n)
    ab = np.zeros((3, n))
    ab[0] = 30 / 12 + well * (i - (n - 1) / 2) ** 2
    ab[1, : n - 1] = -16 / 12
    ab[2, : n - 2] = 1 / 12
    return ab


def strip(m: int, w: int, well: float = 0.002) -> np.ndarray:
    """2D Schrodinger operator on an m x w strip. Bandwidth w."""
    n = m * w
    i, j = np.divmod(np.arange(n), w)
    ab = np.zeros((w + 1, n))
    ab[0] = 4.0 + well * (i - (m - 1) / 2) ** 2 + 0.05 * (j - (w - 1) / 2) ** 2
    ab[1, : n - 1] = np.where(j[: n - 1] < w - 1, -1.0, 0.0)
    ab[w, : n - w] = -1.0
    return ab


def laplacian_squared(n: int) -> np.ndarray:
    """L^2 for the 1D Laplacian L: spectrum (2 - 2 cos(k pi / (n + 1)))^2."""
    ab = np.zeros((3, n))
    ab[0] = 6.0
    ab[0, 0] = ab[0, -1] = 5.0
    ab[1, : n - 1] = -4.0
    ab[2, : n - 2] = 1.0
    return ab


def disordered(n: int, b: int, seed: int) -> np.ndarray:
    rng = np.random.default_rng(seed)
    ab = np.zeros((b + 1, n))
    ab[0] = rng.uniform(0, 2, n)
    for k in range(1, b + 1):
        ab[k, : n - k] = rng.uniform(-1, 1, n - k) / k
    return ab


def certified(ab_or_enc):
    enc = csr_from_band(ab_or_enc) if isinstance(ab_or_enc, np.ndarray) else ab_or_enc
    results = check_bundle(*P.certify_lambda_min_backward(enc))
    return bundle_verdict(results, operator_ref=operator_ref(enc))


# -- the pieces ---------------------------------------------------------------
def test_float_counts_match_lapack_on_random_bands():
    rng = np.random.default_rng(11)
    for _ in range(25):
        n = int(rng.integers(3, 200))
        b = int(rng.integers(1, min(10, n - 1) + 1))
        ab = np.zeros((b + 1, n))
        ab[0] = rng.uniform(0, 5, n)
        for k in range(1, b + 1):
            ab[k, : n - k] = rng.standard_normal(n - k) * rng.choice([0.01, 0.3, 1.0])
        w = np.linalg.eigvalsh(dense_from_band(ab))
        shifts = rng.uniform(w[0] - 1, w[-1] + 1, 9)
        counts, _, ok = B.sturm_counts(ab, shifts)
        expected = np.array([(w < s).sum() for s in shifts])
        assert np.array_equal(counts[ok], expected[ok])


def test_banded_ground_state_matches_lapack_on_random_bands():
    rng = np.random.default_rng(12)
    for _ in range(25):
        n = int(rng.integers(3, 250))
        b = int(rng.integers(1, min(12, n - 1) + 1))
        ab = np.zeros((b + 1, n))
        ab[0] = rng.uniform(0, 5, n) * rng.choice([1, 10])
        for k in range(1, b + 1):
            ab[k, : n - k] = rng.standard_normal(n - k) * rng.choice([0.01, 0.3, 1.0])
        w = np.linalg.eigvalsh(dense_from_band(ab))
        scale = max(1.0, float(np.abs(w).max()))
        res = B.ground_state_banded(ab)
        assert abs(res.lam1 - w[0]) <= 1e-10 * scale
        assert res.residual <= 1e-10 * scale
        assert (w < res.beta).sum() == 1          # beta separates lambda_1 from lambda_2


def test_band_extraction_refuses_what_it_should():
    assert B.band_from_encoding(P.tfim_hamiltonian(4)) is None          # not CSR
    wide = np.zeros((B.MAX_BANDWIDTH + 2, 200))
    wide[0] = 1.0
    wide[-1, :5] = 0.1
    assert B.band_from_encoding(csr_from_band(wide)) is None            # past MAX_BANDWIDTH
    ab = pentadiagonal_schrodinger(50)
    assert np.array_equal(B.band_from_encoding(csr_from_band(ab)), ab)  # round trip


# -- end to end: the real checker accepts the certificate ---------------------
@pytest.mark.parametrize("n", [1000, 4000])
def test_pentadiagonal_verifies_to_machine_precision(n):
    """Before: width 4.2e-9 at n = 1000, ABSTAIN at n = 4000 (the checker
    counted 3 eigenvalues below the producer's beta)."""
    root = certified(pentadiagonal_schrodinger(n))
    assert root.ok and root.rule == "temple_ref", root.reason
    assert root.width < 1e-9


@pytest.mark.parametrize("m,w", [(50, 8), (250, 8), (60, 16)])
def test_strips_verify(m, w):
    """Before: 50 x 8 and 60 x 16 abstained (the checker counted 0 eigenvalues
    below beta); 250 x 8 verified and is here as a guard."""
    root = certified(strip(m, w))
    assert root.ok and root.rule == "temple_ref", root.reason
    assert root.width < 1e-9


@pytest.mark.parametrize("seed", [0, 1])
def test_disordered_bands_verify(seed):
    """Before: the eigenvector converged and the certificate still abstained,
    because beta sat above dozens of eigenvalues."""
    root = certified(disordered(2000, 4, seed))
    assert root.ok and root.rule == "temple_ref", root.reason
    assert root.width < 1e-9


def test_tiny_gap_verifies_and_contains_the_closed_form():
    """Before: ABSTAIN (47 eigenvalues below beta). L^2 at n = 1000 has a gap
    of about 1.5e-9 against a spread of 16; it is a row of the README's
    sturm_be table that the producer could not reach on its own."""
    n = 1000
    root = certified(laplacian_squared(n))
    assert root.ok, root.reason
    lo, hi = root.rederived
    assert lo <= (2 - 2 * np.cos(np.pi / (n + 1))) ** 2 <= hi


def test_degenerate_banded_ground_state_abstains_without_crashing():
    block = pentadiagonal_schrodinger(300)
    both = np.concatenate([block, block], axis=1)
    both[1, 299] = 0.0
    both[2, 298:300] = 0.0                       # two identical, decoupled blocks
    assert not certified(both).ok                # no gap to certify: the honest answer


def test_tridiagonal_route_does_not_need_scipy(monkeypatch):
    """Before: without scipy the tridiagonal route fell back to Lanczos, and
    this case verified with a width of 0.65. It now falls back to the counted
    solver."""
    monkeypatch.setattr(P, "_tridiagonal_ground_state", lambda *a, **k: None)
    root = certified(P.schrodinger_1d(5000))
    assert root.ok and root.rule == "temple_ref", root.reason
    assert root.width < 1e-9


# -- the matrix-free fallback -------------------------------------------------
def test_lanczos_survives_a_restart_from_a_converged_vector():
    """Before: `_ground_state` ran Lanczos three times, each from the previous
    answer. Restarted from a vector converged to 3e-10, the old routine
    returned a Ritz value below the true lambda_1 on this operator (0.0426
    against 0.2756) and a residual of 0.015, then 0.54."""
    ab = strip(50, 8)
    apply = lambda v: B.band_apply(ab, v)  # noqa: E731
    lam1 = float(np.linalg.eigvalsh(dense_from_band(ab))[0])
    x, theta1, _ = P._lanczos_ground_state(apply, ab.shape[1])
    for _ in range(2):
        x, theta1, _ = P._lanczos_ground_state(apply, ab.shape[1], start=x)
        assert np.linalg.norm(apply(x) - theta1 * x) < 1e-9
        assert theta1 >= lam1 - 1e-12            # a Ritz value never undercuts the spectrum
        assert abs(theta1 - lam1) < 1e-10


def test_wide_csr_still_gets_a_converged_ceiling():
    """Past MAX_BANDWIDTH there is no band to factor and no rule to count with;
    the Rayleigh ceiling of the Gershgorin route must still be right."""
    ab = strip(7, 70)                            # n = 490, bandwidth 70
    enc = csr_from_band(ab)
    assert B.band_from_encoding(enc) is None
    x, _, _, apply = P._ground_state(enc)
    mu = float(x @ apply(x)) / float(x @ x)
    assert abs(mu - float(np.linalg.eigvalsh(dense_from_band(ab))[0])) < 1e-10


def test_pauli_sum_ceiling_is_exact():
    """A Pauli sum past DENSE_LIMIT uses the Lanczos fallback; its ceiling must
    land on the exact energy (free-fermion formula for the open chain)."""
    q, field = 10, 1.3
    terms = []
    for k in range(q - 1):
        s = ["I"] * q
        s[k] = s[k + 1] = "Z"
        terms.append((-1.0, "".join(s)))
    for k in range(q):
        s = ["I"] * q
        s[k] = "X"
        terms.append((-field, "".join(s)))
    enc = encode_pauli(q, terms)
    exact = -np.linalg.svd(np.diag(np.full(q, field)) + np.diag(np.ones(q - 1), 1),
                           compute_uv=False).sum()
    x, _, _, apply = P._ground_state(enc)
    mu = float(x @ apply(x)) / float(x @ x)
    assert abs(mu - exact) < 1e-10
