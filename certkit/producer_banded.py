"""Ground-state solvers for the producer: count-guided shift-invert on banded
operators, and the matrix-free Lanczos fallback.

UNTRUSTED, producer-side only, like `producer.py`. Nothing here is part of the
trusted base: a bug in this file can cost coverage (an ABSTAIN), never
soundness, because the checker re-derives every bound and every count from the
operator and the witness alone. The trusted modules must never import it
(`tests/test_trust_boundary.py`).

Why it exists
-------------
The checker's `sturm_be` rule can count eigenvalues of a banded operator of
bandwidth up to `MAX_BANDWIDTH` at sizes far past `DENSE_LIMIT`. The producer
could not keep up there: every operator that was neither dense-sized nor
tridiagonal went through three passes of 120-step Lanczos, and the gap
parameter was the midpoint of two Ritz values. On banded operators of
bandwidth 2..64 that gave an unconverged vector, or a converged vector and a
beta with dozens of eigenvalues below it.

Count-guided shift-invert
-------------------------
1. Read the band out of the CSR encoding.
2. Run the float banded LDL^T recurrence -- the same recurrence
   `backward_error.sweep_banded` audits -- at many shifts at once, and use the
   negative-pivot counts to bracket lambda_1 and lambda_2 (multisection: one
   pass over the matrix narrows both brackets by the number of shifts).
3. Factor once just below lambda_1, where the shifted matrix is positive
   definite, and run inverse iteration to a machine-precision eigenvector.
4. Pick beta inside (lambda_1, lambda_2) by the criterion `_choose_beta` uses
   for tridiagonals: count exactly 1, pivots furthest from zero.

Cost: O(n b^2) per pass, the order of the checker's own sweep, in plain numpy.
No scipy needed, so it is also the tridiagonal fallback when scipy is absent.

`lanczos_ground_state` is the fallback for operators with no band to factor
(Pauli sums, wide CSR): thick restart, a residual test, and a projected matrix
formed as V^T A V.
"""

from __future__ import annotations

from dataclasses import dataclass, field

import numpy as np

from .banded import MAX_BANDWIDTH   # the producer may import the trusted side; never the reverse

_TINY = 2.2250738585072014e-308
_EPS = 2.0 ** -52


# ---------------------------------------------------------------------------
# band storage
# ---------------------------------------------------------------------------
def band_from_encoding(enc: dict, max_bandwidth: int = MAX_BANDWIDTH):
    """Lower band of a `sparse_csr_symmetric_real` encoding.

    Returns `ab` with ab[k, i] = A[i + k, i] for k = 0..b (zero past the end),
    or None if the encoding is not CSR, is wider than `max_bandwidth`, or is
    not symmetric to the last bit (the checker would refuse it anyway).
    """
    if enc.get("kind") != "sparse_csr_symmetric_real":
        return None
    n = int(enc["n"])
    if n == 0:
        return None
    indptr = np.asarray(enc["indptr"], dtype=np.int64)
    indices = np.asarray(enc["indices"], dtype=np.int64)
    data = np.array([float.fromhex(v) for v in enc["data"]], dtype=float)
    if len(indices) == 0:
        return np.zeros((1, n))
    rows = np.repeat(np.arange(n, dtype=np.int64), np.diff(indptr))
    off = rows - indices
    nz = data != 0.0
    b = int(np.abs(off[nz]).max()) if nz.any() else 0
    if b > max_bandwidth:
        return None
    lower = np.zeros((b + 1, n))
    upper = np.zeros((b + 1, n))
    lo = (off >= 0) & nz
    up = (off <= 0) & nz
    np.add.at(lower, (off[lo], indices[lo]), data[lo])       # A[i, j], i >= j, at [i - j, j]
    np.add.at(upper, (-off[up], rows[up]), data[up])         # A[i, j], i <= j, at [j - i, i]
    if not np.array_equal(lower, upper):
        return None
    return lower


def band_apply(ab: np.ndarray, x: np.ndarray) -> np.ndarray:
    """y = A x from the lower band."""
    n = ab.shape[1]
    y = ab[0] * x
    for k in range(1, ab.shape[0]):
        y[k:] += ab[k, : n - k] * x[: n - k]
        y[: n - k] += ab[k, : n - k] * x[k:]
    return y


def _gershgorin(ab: np.ndarray):
    n = ab.shape[1]
    radius = np.zeros(n)
    for k in range(1, ab.shape[0]):
        a = np.abs(ab[k, : n - k])
        radius[k:] += a
        radius[: n - k] += a
    return float((ab[0] - radius).min()), float((ab[0] + radius).max())


# ---------------------------------------------------------------------------
# the float banded LDL^T recurrence, many shifts at once
# ---------------------------------------------------------------------------
def sturm_counts(ab: np.ndarray, shifts) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Negative-pivot counts of A - s I for every s in `shifts`, in one pass.

    Returns (counts, min_abs_pivot, ok). `ok[i]` is False where the recurrence
    left the finite range for shift i; that count is not to be used.

    Same elimination order as `backward_error.sweep_banded` (no pivoting,
    column by column), so a count seen here is the count the checker's float
    sweep sees at the same shift, up to the order of summation.
    """
    shifts = np.atleast_1d(np.asarray(shifts, dtype=float))
    s_count = len(shifts)
    b = ab.shape[0] - 1
    n = ab.shape[1]
    if b == 0:
        d = ab[0][None, :] - shifts[:, None]
        return (d < 0).sum(axis=1), np.abs(d).min(axis=1), np.ones(s_count, bool)

    w = b + 1
    win = np.zeros((s_count, w, w))
    for c in range(min(w, n)):
        kmax = min(b, w - 1 - c, n - 1 - c)
        col = ab[: kmax + 1, c]
        win[:, c : c + kmax + 1, c] = col
        win[:, c, c : c + kmax + 1] = col
        win[:, c, c] -= shifts
    counts = np.zeros(s_count, dtype=np.int64)
    minpiv = np.full(s_count, np.inf)
    ok = np.ones(s_count, dtype=bool)
    ks = np.arange(b, -1, -1)

    with np.errstate(all="ignore"):
        for j in range(n):
            d = win[:, 0, 0].copy()
            ok &= np.isfinite(d)
            d[d == 0.0] = -_TINY
            counts += d < 0
            np.minimum(minpiv, np.abs(d), out=minpiv)
            col = win[:, 1:, 0]
            win[:, 1:, 1:] -= (col / d[:, None])[:, :, None] * col[:, None, :]
            win[:, :-1, :-1] = win[:, 1:, 1:].copy()
            r = j + w
            if r < n:
                vals = ab[ks, r - ks]
                win[:, -1, :] = vals
                win[:, :, -1] = vals
                win[:, -1, -1] -= shifts
            else:
                win[:, -1, :] = 0.0
                win[:, :, -1] = 0.0
    return counts, minpiv, ok


def ldl_factor(ab: np.ndarray, shift: float):
    """A - shift I = L D L^T without pivoting. Returns (lband, d) with
    lband[k - 1, j] = L[j + k, j]. Meant for shifts below lambda_1, where the
    matrix is positive definite and no pivoting is needed."""
    b = ab.shape[0] - 1
    n = ab.shape[1]
    d = np.empty(n)
    lband = np.zeros((max(b, 1), n))
    if b == 0:
        d[:] = ab[0] - shift
        return lband, d
    w = b + 1
    win = np.zeros((w, w))
    for c in range(min(w, n)):
        kmax = min(b, w - 1 - c, n - 1 - c)
        col = ab[: kmax + 1, c]
        win[c : c + kmax + 1, c] = col
        win[c, c : c + kmax + 1] = col
        win[c, c] -= shift
    ks = np.arange(b, -1, -1)
    with np.errstate(all="ignore"):
        for j in range(n):
            dj = win[0, 0]
            if dj == 0.0:
                dj = _TINY
            d[j] = dj
            col = win[1:, 0].copy()
            l = col / dj
            lband[:, j] = l
            win[1:, 1:] -= np.outer(l, col)
            win[:-1, :-1] = win[1:, 1:].copy()
            r = j + w
            win[-1, :] = 0.0
            win[:, -1] = 0.0
            if r < n:
                vals = ab[ks, r - ks]
                win[-1, :] = vals
                win[:, -1] = vals
                win[-1, -1] -= shift
    return lband, d


def ldl_solve(lband: np.ndarray, d: np.ndarray, rhs: np.ndarray) -> np.ndarray:
    """Solve L D L^T y = rhs."""
    n = len(d)
    b = lband.shape[0]
    y = np.array(rhs, dtype=float)
    with np.errstate(all="ignore"):       # a breakdown shows up as a non-finite norm
        for j in range(n - 1):
            m = min(b, n - 1 - j)
            y[j + 1 : j + 1 + m] -= lband[:m, j] * y[j]
        y /= d
        for j in range(n - 2, -1, -1):
            m = min(b, n - 1 - j)
            y[j] -= lband[:m, j] @ y[j + 1 : j + 1 + m]
    return y


# ---------------------------------------------------------------------------
# locating lambda_1 and lambda_2 by multisection on the count
# ---------------------------------------------------------------------------
@dataclass
class BandedResult:
    x: np.ndarray
    lam1: float                 # Rayleigh quotient of x
    lam2: float                 # midpoint of the bracket found for lambda_2
    beta: float                 # gap parameter with float count exactly 1
    residual: float             # ||A x - lam1 x|| / ||x||
    bandwidth: int
    passes: int                 # count passes over the matrix
    solves: int                 # banded solves
    bracket1: tuple = (0.0, 0.0)
    bracket2: tuple = (0.0, 0.0)
    resolved: bool = True       # False if lambda_1, lambda_2 could not be separated
    notes: list = field(default_factory=list)


def _shifts_per_pass(b: int) -> int:
    return int(min(256, max(16, 24000 // ((b + 1) * (b + 1)))))


def locate_two_lowest(ab: np.ndarray, rel: float = 1e-2, max_passes: int = 14):
    """Brackets (a1, b1) for lambda_1 and (a2, b2) for lambda_2 from float
    Sturm counts: count(a1) = 0, count(b1) >= 1, count(a2) <= 1, count(b2) >= 2.

    Refines until the lambda_1 bracket is narrower than `rel` times the gap
    between the brackets. Returns (a1, b1, a2, b2, passes, resolved).
    """
    n = ab.shape[1]
    b = ab.shape[0] - 1
    glo, ghi = _gershgorin(ab)
    scale = max(abs(glo), abs(ghi), _TINY)
    floor = 4.0 * _EPS * scale
    pad = 1e-6 * scale + _TINY
    diag = np.sort(ab[0])
    # lambda_1 <= smallest diagonal entry, lambda_2 <= second smallest (Cauchy
    # interlacing on a 2x2 principal block). Both are only starting brackets;
    # the counts below decide.
    a1 = glo - pad
    b1 = float(diag[0]) + pad
    a2 = a1
    b2 = (float(diag[1]) if n > 1 else ghi) + pad
    s_total = _shifts_per_pass(b)
    passes = 0

    def refine(lo, hi, k):
        return np.linspace(lo, hi, k + 2)[1:-1]

    # make sure the outer ends say what they should
    counts, _, ok = sturm_counts(ab, [a1, b1, b2])
    passes += 1
    if not (ok[0] and counts[0] == 0):
        a1 = a2 = glo - 1e-3 * scale - pad
    if not (ok[1] and counts[1] >= 1):
        b1 = ghi + pad
    if not (ok[2] and counts[2] >= 2):
        b2 = ghi + pad
    if n == 1:
        return a1, b1, b1, b1 + 1.0, passes, True

    while passes < max_passes:
        w1 = b1 - a1
        w2 = b2 - a2
        gap = a2 - b1
        done1 = w1 <= max(rel * gap, floor) if gap > 0 else w1 <= floor
        done2 = w2 <= max(4 * rel * gap, floor) if gap > 0 else w2 <= floor
        if done1 and done2:
            break
        if a2 < b1:                      # brackets still overlap: one grid
            lo, hi = a1, b2
            grid = refine(lo, hi, s_total)
        else:
            k1 = s_total // 2 if not done1 else 0
            k2 = s_total - k1 if not done2 else 0
            if k1 == 0 and k2 == 0:
                break
            parts = []
            if k1:
                parts.append(refine(a1, b1, k1))
            if k2:
                parts.append(refine(a2, b2, k2))
            grid = np.concatenate(parts)
        counts, _, ok = sturm_counts(ab, grid)
        passes += 1
        moved = False
        for s, c, good in zip(grid, counts, ok):
            if not good:
                continue
            if c == 0 and s > a1 and s < b1:
                a1 = float(s); moved = True
            if c >= 1 and s < b1 and s > a1:
                b1 = float(s); moved = True
        a2 = max(a2, a1)
        for s, c, good in zip(grid, counts, ok):
            if not good:
                continue
            if c <= 1 and s > a2 and s < b2:
                a2 = float(s); moved = True
            if c >= 2 and s < b2 and s > a2:
                b2 = float(s); moved = True
        if not moved:
            break
    resolved = a2 >= b1 and (a2 - b1) > 0
    return a1, b1, a2, b2, passes, resolved


def ground_state_banded(enc_or_band, *, max_bandwidth: int = MAX_BANDWIDTH,
                        seed: int = 0, max_iter: int = 14):
    """Ground state, lambda_2 estimate and gap parameter for a banded operator.

    Accepts a CSR encoding or a lower-band array. Returns None when the
    operator is not a banded CSR, so the caller can fall back.
    """
    ab = enc_or_band if isinstance(enc_or_band, np.ndarray) else band_from_encoding(
        enc_or_band, max_bandwidth)
    if ab is None:
        return None
    n = ab.shape[1]
    b = ab.shape[0] - 1
    notes: list[str] = []
    a1, b1, a2, b2, passes, resolved = locate_two_lowest(ab)
    if not resolved:
        notes.append("lambda_1 and lambda_2 not separated by the float count")

    glo, ghi = _gershgorin(ab)
    norm_a = max(abs(glo), abs(ghi), _TINY)

    # inverse iteration just below lambda_1: positive definite, no pivoting
    sigma = a1
    lband, d = ldl_factor(ab, sigma)
    if not (np.all(np.isfinite(d)) and np.all(d > 0)):
        # the float factorisation disagrees with the count; step back a little
        sigma = a1 - max(b1 - a1, 16 * _EPS * norm_a)
        lband, d = ldl_factor(ab, sigma)
        notes.append("stepped the shift back to keep the factor positive definite")
    rng = np.random.default_rng(seed)
    x = rng.standard_normal(n)
    x /= np.linalg.norm(x)
    best = None
    solves = 0
    target = 4.0 * _EPS * norm_a
    for _ in range(max_iter):
        y = ldl_solve(lband, d, x)
        solves += 1
        ny = np.linalg.norm(y)
        if not np.isfinite(ny) or ny == 0.0:
            notes.append("inverse iteration broke down")
            break
        x = y / ny
        ax = band_apply(ab, x)
        mu = float(x @ ax)
        res = float(np.linalg.norm(ax - mu * x))
        if best is None or res < best[2]:
            stalled = best is not None and res > 0.5 * best[2]
            best = (x.copy(), mu, res)
            if res <= target or stalled:
                break
        else:
            break
    if best is None:
        x = np.zeros(n); x[int(np.argmin(ab[0]))] = 1.0
        ax = band_apply(ab, x); mu = float(x @ ax)
        best = (x, mu, float(np.linalg.norm(ax - mu * x)))
    x, mu, res = best

    # gap parameter: count exactly 1, pivots as far from zero as possible
    lam2 = 0.5 * (a2 + b2)
    beta = 0.5 * (mu + lam2)
    if resolved:
        lo, hi = max(b1, mu), a2
        fracs = np.array([0.5, 0.4, 0.6, 0.3, 0.7, 0.2, 0.8, 0.45, 0.55, 0.35, 0.65, 0.25, 0.75])
        cands = lo + fracs * (hi - lo)
        counts, minpiv, ok = sturm_counts(ab, cands)
        passes += 1
        good = ok & (counts == 1)
        if good.any():
            # prefer big pivots; break near-ties toward the middle of the gap
            score = np.where(good, minpiv * (1.0 - 0.5 * np.abs(fracs - 0.5)), -1.0)
            beta = float(cands[int(np.argmax(score))])
        else:
            notes.append("no candidate beta had float count 1")
    return BandedResult(x=x, lam1=mu, lam2=lam2, beta=beta, residual=res, bandwidth=b,
                        passes=passes, solves=solves, bracket1=(a1, b1), bracket2=(a2, b2),
                        resolved=resolved, notes=notes)


# ---------------------------------------------------------------------------
# repaired matrix-free fallback
# ---------------------------------------------------------------------------
def lanczos_ground_state(apply, n: int, *, start=None, k: int = 120, keep: int = 4,
                         max_restarts: int = 60, tol: float = 1e-13, seed: int = 0):
    """Thick-restart Lanczos for the lowest eigenpair, with a convergence test.

    What it guards against, each of which the earlier three-pass driver did:
      * running a fixed number of steps whether or not the vector converged;
      * restarting from a converged vector, which turned it into noise (the
        next Lanczos vector is normalised rounding error, and the tridiagonal
        then no longer represents the operator);
      * a Ritz value below the spectrum after orthogonality is lost. The
        projected matrix here is formed as V^T A V, so that cannot happen.
    Two Gram-Schmidt passes per step.

    Returns (x, theta_1, theta_2, residual_norm, matvecs).
    """
    rng = np.random.default_rng(seed)
    k = max(2, min(k, n))
    keep = max(1, min(keep, k - 1))
    q = np.array(start, dtype=float) if start is not None else rng.standard_normal(n)
    q /= np.linalg.norm(q)
    v = np.empty((k, n))              # basis vectors, one per row
    av = np.empty((k, n))             # their images under A
    v[0] = q
    size = 1                          # basis vectors held
    imaged = 0                        # how many of them have an image stored
    matvecs = 0
    x, theta1, theta2, res = q, 0.0, 1.0, np.inf
    for _ in range(max_restarts):
        while imaged < size:
            w = apply(v[imaged])
            matvecs += 1
            av[imaged] = w
            imaged += 1
            if size == k:
                continue
            basis = v[:size]
            r = w - basis.T @ (basis @ w)
            r -= basis.T @ (basis @ r)
            nr = float(np.linalg.norm(r))
            if nr <= 1e-12 * max(1.0, float(np.linalg.norm(w))):
                break                 # invariant subspace: the Ritz pairs are exact
            v[size] = r / nr
            size += 1
        basis, images = v[:size], av[:size]
        t = basis @ images.T
        t = 0.5 * (t + t.T)
        vals, vecs = np.linalg.eigh(t)
        x = basis.T @ vecs[:, 0]
        ax = images.T @ vecs[:, 0]
        nx = float(np.linalg.norm(x))
        x /= nx; ax /= nx
        theta1 = float(x @ ax)
        theta2 = float(vals[1]) if len(vals) > 1 else theta1 + 1.0
        res = float(np.linalg.norm(ax - theta1 * x))
        scale = max(abs(float(vals[0])), abs(float(vals[-1])), 1.0)
        if res <= tol * scale or size < k:
            break
        # thick restart: keep the lowest Ritz vectors (their images come for
        # free as combinations of stored images) plus the newest residual
        m = min(keep, len(vals) - 1)
        y = basis.T @ vecs[:, :m]
        ay = images.T @ vecs[:, :m]
        y, rfac = np.linalg.qr(y)
        ay = np.linalg.solve(rfac.T, ay.T).T
        r = ax - theta1 * x
        r -= y @ (y.T @ r)
        r -= y @ (y.T @ r)
        nr = float(np.linalg.norm(r))
        v[:m] = y.T
        av[:m] = ay.T
        size = imaged = m
        if nr <= 0.0:
            break
        v[m] = r / nr
        size = m + 1
    return x, theta1, theta2, res, matvecs
