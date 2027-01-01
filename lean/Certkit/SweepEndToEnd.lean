import Certkit.Interval
import Certkit.Soundness

/-!
# The tridiagonal float sweep, end to end

`Soundness.lean` proves the pieces behind `backward_error.sweep` one at a time:
the per-step rounding collection (`sweep_backward_bound`), the per-row bound
(`sweep_row_bound`), row sum against operator norm
(`l2_opNorm_le_rowSum_of_isHermitian`), Weyl (`weyl_shift`) and the inertia
count (`inertia_count_below`). This file joins them. Its last theorem,
`sweep_bracket_count`, says: if two sweeps satisfy the one-rounding model, their
runtime bounds are covered by the margins to `β`, and their counts agree, then
that count is the number of eigenvalues of `A` below `β`.

What is assumed, as hypotheses:
* each float operation commits one relative error of size at most `u`
  (`SweepTrace`), which is what the `_finite_normal` guards in `sweep` are for;
* one outward step after a rounded operation is enough (`OutwardModel`).

What is not covered: that the Python code computes the quantities named here.
-/

namespace Certkit

open Matrix
open scoped Matrix.Norms.L2Operator

/-! ### Outward rounding

`Interval.RoundingModel` uses one `ulp` for both neighbours of a float. At a
power of two the gap below is half the gap above, so binary64 with `nextafter`
does not satisfy it (`roundingModel_excludes_binary64`). `OutwardModel` keeps the
two gaps apart, and gives the same two facts the interval layer uses. -/

/-- Two facts about binary64 that no `RoundingModel` satisfies together:
    `1 + 2⁻⁵³` rounds to `1`, and `nextafter(1, -∞) = 1 - 2⁻⁵³`. -/
theorem roundingModel_excludes_binary64 (R : RoundingModel) {v : ℝ} (hv : 0 < v)
    (hfl : R.fl (1 + v) = 1) (hdown : R.down 1 = 1 - v) : False := by
  have h1 := R.correctly_rounded (1 + v)
  rw [hfl] at h1
  have h2 := (abs_le.mp h1).1
  have h3 := R.widens_down 1
  rw [hdown] at h3
  linarith

/-- Round to nearest, then step outward, with separate gaps below and above. -/
structure OutwardModel where
  fl : ℝ → ℝ
  down : ℝ → ℝ
  up : ℝ → ℝ
  gapBelow : ℝ → ℝ
  gapAbove : ℝ → ℝ
  gapBelow_nonneg : ∀ y, 0 ≤ gapBelow y
  gapAbove_nonneg : ∀ y, 0 ≤ gapAbove y
  /-- An `x` below `fl x` is within half the gap below `fl x`. -/
  round_from_below : ∀ x, fl x - x ≤ gapBelow (fl x) / 2
  /-- An `x` above `fl x` is within half the gap above `fl x`. -/
  round_from_above : ∀ x, x - fl x ≤ gapAbove (fl x) / 2
  steps_down : ∀ y, down y ≤ y - gapBelow y
  steps_up : ∀ y, y + gapAbove y ≤ up y

namespace OutwardModel

variable (R : OutwardModel)

theorem down_fl_le (x : ℝ) : R.down (R.fl x) ≤ x := by
  have h1 := R.steps_down (R.fl x)
  have h2 := R.round_from_below x
  have h3 := R.gapBelow_nonneg (R.fl x)
  linarith

theorem le_up_fl (x : ℝ) : x ≤ R.up (R.fl x) := by
  have h1 := R.steps_up (R.fl x)
  have h2 := R.round_from_above x
  have h3 := R.gapAbove_nonneg (R.fl x)
  linarith

/-- The upper endpoint `sweep` accumulates for one row, operation by operation:
    `eta * Iv(|p|)`, then `+ two_u * Iv(|b_prev|)`, then `+ two_u * Iv(|b_next|)`. -/
noncomputable def rowHi (eta twoU p bprev bnext : ℝ) : ℝ :=
  R.up (R.fl (R.up (R.fl (R.up (R.fl (eta * |p|)) + R.up (R.fl (twoU * |bprev|))))
    + R.up (R.fl (twoU * |bnext|))))

/-- That endpoint is at least the real number it stands for. -/
theorem le_rowHi (eta twoU p bprev bnext : ℝ) :
    eta * |p| + twoU * |bprev| + twoU * |bnext| ≤ R.rowHi eta twoU p bprev bnext := by
  unfold rowHi
  have h1 := R.le_up_fl (eta * |p|)
  have h2 := R.le_up_fl (twoU * |bprev|)
  have h3 := R.le_up_fl (twoU * |bnext|)
  have h4 := R.le_up_fl (R.up (R.fl (eta * |p|)) + R.up (R.fl (twoU * |bprev|)))
  have h5 := R.le_up_fl (R.up (R.fl (R.up (R.fl (eta * |p|)) + R.up (R.fl (twoU * |bprev|))))
    + R.up (R.fl (twoU * |bnext|)))
  linarith

end OutwardModel

/-! ### Symmetric tridiagonal matrices -/

/-- Diagonal `a 0, …, a (n-1)` and off-diagonal `b 0, …, b (n-2)`. -/
noncomputable def tridiag (n : ℕ) (a b : ℕ → ℝ) : Matrix (Fin n) (Fin n) ℝ :=
  Matrix.of fun i j =>
    (if j.val = i.val then a i.val else 0)
      + (if j.val = i.val + 1 then b i.val else 0)
      + (if i.val = j.val + 1 then b j.val else 0)

theorem tridiag_apply (n : ℕ) (a b : ℕ → ℝ) (i j : Fin n) :
    tridiag n a b i j =
      (if j.val = i.val then a i.val else 0)
        + (if j.val = i.val + 1 then b i.val else 0)
        + (if i.val = j.val + 1 then b j.val else 0) := rfl

theorem tridiag_isHermitian (n : ℕ) (a b : ℕ → ℝ) : (tridiag n a b).IsHermitian := by
  refine Matrix.IsHermitian.ext fun i j => ?_
  rw [star_trivial, tridiag_apply, tridiag_apply]
  by_cases h : j.val = i.val
  · have h1 : ¬ (j.val = i.val + 1) := by omega
    have h2 : ¬ (i.val = j.val + 1) := by omega
    rw [if_pos h.symm, if_pos h, if_neg h1, if_neg h2, h]
  · rw [if_neg h, if_neg (Ne.symm h)]
    ring

theorem tridiag_sub (n : ℕ) (a a' b b' : ℕ → ℝ) :
    tridiag n a b - tridiag n a' b' = tridiag n (fun j => a j - a' j) (fun j => b j - b' j) := by
  ext i j
  rw [Matrix.sub_apply, tridiag_apply, tridiag_apply, tridiag_apply]
  split_ifs <;> ring

/-- A sum over `Fin n` that only sees the index with value `m`. -/
private lemma sum_fin_eq (n m : ℕ) (f : ℕ → ℝ) :
    (∑ k : Fin n, if k.val = m then f k.val else 0) = if m < n then f m else 0 := by
  by_cases h : m < n
  · rw [if_pos h, Finset.sum_eq_single (⟨m, h⟩ : Fin n)]
    · simp
    · intro k _ hk
      rw [if_neg]
      intro hkm
      exact hk (Fin.ext hkm)
    · intro hk
      exact absurd (Finset.mem_univ _) hk
  · rw [if_neg h]
    refine Finset.sum_eq_zero fun k _ => ?_
    have := k.isLt
    rw [if_neg (by omega)]

/-- The absolute row sum of a tridiagonal matrix, neighbours written out. -/
theorem tridiag_row_sum (n : ℕ) (a b : ℕ → ℝ) (i : Fin n) :
    ∑ j, |tridiag n a b i j| =
      |a i.val| + (if i.val + 1 < n then |b i.val| else 0)
        + (if 0 < i.val then |b (i.val - 1)| else 0) := by
  have hsplit : ∀ j : Fin n, |tridiag n a b i j| =
      (if j.val = i.val then |a i.val| else 0)
        + (if j.val = i.val + 1 then |b i.val| else 0)
        + (if j.val = i.val - 1 then (if 0 < i.val then |b j.val| else 0) else 0) := by
    intro j
    rw [tridiag_apply]
    rcases lt_trichotomy j.val i.val with h | h | h
    · have e1 : ¬ j.val = i.val := by omega
      have e2 : ¬ j.val = i.val + 1 := by omega
      have e3 : 0 < i.val := by omega
      by_cases h' : i.val = j.val + 1
      · have e4 : j.val = i.val - 1 := by omega
        simp only [if_neg e1, if_neg e2, if_pos h', if_pos e4, if_pos e3, zero_add]
      · have e4 : ¬ j.val = i.val - 1 := by omega
        simp only [if_neg e1, if_neg e2, if_neg h', if_neg e4, add_zero, abs_zero]
    · have e2 : ¬ j.val = i.val + 1 := by omega
      have e3 : ¬ i.val = j.val + 1 := by omega
      by_cases h0 : 0 < i.val
      · have e4 : ¬ j.val = i.val - 1 := by omega
        simp only [if_pos h, if_neg e2, if_neg e3, if_neg e4, add_zero]
      · simp only [if_pos h, if_neg e2, if_neg e3, if_neg h0, ite_self, add_zero]
    · have e1 : ¬ j.val = i.val := by omega
      have e3 : ¬ i.val = j.val + 1 := by omega
      have e4 : ¬ j.val = i.val - 1 := by omega
      by_cases h' : j.val = i.val + 1
      · simp only [if_neg e1, if_pos h', if_neg e3, if_neg e4, add_zero, zero_add]
      · simp only [if_neg e1, if_neg h', if_neg e3, if_neg e4, add_zero, abs_zero]
  have hi := i.isLt
  have hi' : i.val - 1 < n := by omega
  rw [Finset.sum_congr (rfl : (Finset.univ : Finset (Fin n)) = Finset.univ)
      (fun j _ => hsplit j), Finset.sum_add_distrib, Finset.sum_add_distrib,
    sum_fin_eq n i.val (fun _ => |a i.val|),
    sum_fin_eq n (i.val + 1) (fun _ => |b i.val|),
    sum_fin_eq n (i.val - 1) (fun k => if 0 < i.val then |b k| else 0),
    if_pos hi, if_pos hi']

/-! ### The factorisation a pivot sequence defines -/

/-- Unit lower bidiagonal factor, with `l k` in position `(k+1, k)`. -/
noncomputable def lowerBidiag (n : ℕ) (l : ℕ → ℝ) : Matrix (Fin n) (Fin n) ℝ :=
  Matrix.of fun i k =>
    (if k.val = i.val then 1 else 0) + (if i.val = k.val + 1 then l k.val else 0)

theorem lowerBidiag_apply (n : ℕ) (l : ℕ → ℝ) (i k : Fin n) :
    lowerBidiag n l i k =
      (if k.val = i.val then 1 else 0) + (if i.val = k.val + 1 then l k.val else 0) := rfl

/-- A sequence obeying the exact Sturm recurrence for `(a, b)` at shift `σ`
    factors `tridiag n a b - σ • 1` as `L D Lᵀ` with `L` unit lower triangular. -/
theorem tridiag_eq_ldl {n : ℕ} {a b d : ℕ → ℝ} {σ : ℝ}
    (hd : ∀ j, j < n → d j ≠ 0)
    (h0 : 0 < n → d 0 = a 0 - σ)
    (hS : ∀ j, j + 1 < n → d (j + 1) = a (j + 1) - σ - b j ^ 2 / d j) :
    tridiag n a b - σ • (1 : Matrix (Fin n) (Fin n) ℝ) =
      lowerBidiag n (fun k => b k / d k) * Matrix.diagonal (fun i : Fin n => d i.val) *
        (lowerBidiag n (fun k => b k / d k))ᵀ := by
  ext i j
  have hi := i.isLt
  have hj := j.isLt
  rw [Matrix.mul_apply]
  have hterm : ∀ k : Fin n,
      (lowerBidiag n (fun k => b k / d k) * Matrix.diagonal (fun i : Fin n => d i.val)) i k *
        (lowerBidiag n (fun k => b k / d k))ᵀ k j =
      (if k.val = i.val then
          d k.val * ((if k.val = j.val then 1 else 0)
            + (if j.val = k.val + 1 then b k.val / d k.val else 0)) else 0)
        + (if k.val = i.val - 1 then
            (if 0 < i.val then b k.val / d k.val * d k.val *
              ((if k.val = j.val then 1 else 0)
                + (if j.val = k.val + 1 then b k.val / d k.val else 0)) else 0) else 0) := by
    intro k
    rw [Matrix.mul_diagonal, Matrix.transpose_apply, lowerBidiag_apply, lowerBidiag_apply]
    by_cases h1 : k.val = i.val
    · have e2 : ¬ i.val = k.val + 1 := by omega
      by_cases h2 : 0 < i.val
      · have e3 : ¬ k.val = i.val - 1 := by omega
        simp only [if_pos h1, if_neg e2, if_neg e3]
        ring
      · simp only [if_pos h1, if_neg e2, if_neg h2, ite_self]
        ring
    · by_cases h2 : i.val = k.val + 1
      · have e3 : k.val = i.val - 1 := by omega
        have e4 : 0 < i.val := by omega
        simp only [if_neg h1, if_pos h2, if_pos e3, if_pos e4]
        ring
      · by_cases h3 : k.val = i.val - 1
        · have e4 : ¬ 0 < i.val := by omega
          simp only [if_neg h1, if_neg h2, if_neg e4, ite_self]
          ring
        · simp only [if_neg h1, if_neg h2, if_neg h3]
          ring
  have hi' : i.val - 1 < n := by omega
  rw [Finset.sum_congr (rfl : (Finset.univ : Finset (Fin n)) = Finset.univ)
      (fun k _ => hterm k), Finset.sum_add_distrib,
    sum_fin_eq n i.val (fun k => d k * ((if k = j.val then 1 else 0)
      + (if j.val = k + 1 then b k / d k else 0))),
    sum_fin_eq n (i.val - 1) (fun k => if 0 < i.val then b k / d k * d k *
      ((if k = j.val then 1 else 0) + (if j.val = k + 1 then b k / d k else 0)) else 0),
    if_pos hi, if_pos hi']
  rw [Matrix.sub_apply, Matrix.smul_apply, Matrix.one_apply, smul_eq_mul, tridiag_apply]
  have hdi : d i.val ≠ 0 := hd _ hi
  rcases lt_trichotomy j.val i.val with h | h | h
  · -- below the diagonal
    have hpos : 0 < i.val := by omega
    have hdp : d (i.val - 1) ≠ 0 := hd _ hi'
    have e1 : ¬ j.val = i.val := by omega
    have e2 : ¬ j.val = i.val + 1 := by omega
    have e3 : ¬ i = j := fun hij => e1 (congrArg Fin.val hij.symm)
    have e4 : ¬ i.val = j.val := by omega
    have e5 : ¬ j.val = i.val - 1 + 1 := by omega
    by_cases h' : i.val = j.val + 1
    · have e6 : i.val - 1 = j.val := by omega
      simp only [if_neg e1, if_neg e2, if_neg e3, if_neg e4, if_neg e5, if_pos h', if_pos e6,
        if_pos hpos]
      rw [div_mul_cancel₀ _ hdp, e6]
      ring
    · have e6 : ¬ i.val - 1 = j.val := by omega
      simp only [if_neg e1, if_neg e2, if_neg e3, if_neg e4, if_neg e5, if_neg h', if_neg e6,
        if_pos hpos]
      ring
  · -- on the diagonal
    have e2 : ¬ j.val = i.val + 1 := by omega
    have e3 : ¬ i.val = j.val + 1 := by omega
    have hij : i = j := Fin.ext h.symm
    by_cases hpos : 0 < i.val
    · have hdp : d (i.val - 1) ≠ 0 := hd _ hi'
      have e5 : ¬ i.val - 1 = j.val := by omega
      have e6 : j.val = i.val - 1 + 1 := by omega
      have hcancel : i.val - 1 + 1 = i.val := by omega
      have hrec := hS (i.val - 1) (by omega)
      rw [hcancel] at hrec
      simp only [if_pos h, if_neg e2, if_neg e3, if_pos hij, if_pos h.symm, if_neg e5,
        if_pos e6, if_pos hpos]
      rw [div_mul_cancel₀ _ hdp, hrec]
      ring
    · have hz : i.val = 0 := by omega
      have hfirst := h0 (by omega)
      simp only [if_pos h, if_neg e2, if_neg e3, if_pos hij, if_pos h.symm, if_neg hpos]
      rw [hz, hfirst]
      ring
  · -- above the diagonal
    have e1 : ¬ j.val = i.val := by omega
    have e2 : ¬ i.val = j.val + 1 := by omega
    have e3 : ¬ i = j := fun hij => e1 (congrArg Fin.val hij.symm)
    have e4 : ¬ i.val = j.val := by omega
    have hzero : (if 0 < i.val then b (i.val - 1) / d (i.val - 1) * d (i.val - 1) *
        ((if i.val - 1 = j.val then (1 : ℝ) else 0)
          + (if j.val = i.val - 1 + 1 then b (i.val - 1) / d (i.val - 1) else 0)) else 0) = 0 := by
      by_cases hpos : 0 < i.val
      · have e5 : ¬ i.val - 1 = j.val := by omega
        have e6 : ¬ j.val = i.val - 1 + 1 := by omega
        simp only [if_pos hpos, if_neg e5, if_neg e6]
        ring
      · simp only [if_neg hpos]
    rw [hzero]
    by_cases h' : j.val = i.val + 1
    · have hq : d i.val * (b i.val / d i.val) = b i.val := by
        rw [mul_comm, div_mul_cancel₀ _ hdi]
      simp only [if_neg e1, if_neg e2, if_neg e3, if_neg e4, if_pos h', zero_add]
      rw [hq]
      ring
    · simp only [if_neg e1, if_neg e2, if_neg e3, if_neg e4, if_neg h']
      ring

/-- `inertia_count_below` for a *lower* triangular factor, which is what the
    forward sweep builds. `L.BlockTriangular id` means *upper* triangular in
    mathlib, so this applies that theorem with the order on the index reversed.
    The reversed order is named outright: `inferInstanceAs` would rebuild it from
    the ordinary order on `Fin n` and hand back the wrong direction. -/
theorem inertia_count_below_lower {n : ℕ} {A : Matrix (Fin n) (Fin n) ℝ}
    (hA : A.IsHermitian) (β : ℝ) (d : Fin n → ℝ) (hd : ∀ i, d i ≠ 0)
    (L : Matrix (Fin n) (Fin n) ℝ) (hLtri : ∀ i j, i < j → L i j = 0)
    (hLdiag : ∀ i, L i i = 1)
    (hLeq : A - β • (1 : Matrix (Fin n) (Fin n) ℝ) = L * Matrix.diagonal d * Lᵀ) :
    (Finset.univ.filter fun i => d i < 0).card
      = (Finset.univ.filter fun i => hA.eigenvalues i < β).card :=
  @inertia_count_below (Fin n) _ _ A hA (OrderDual.instLinearOrder (Fin n)) β d hd
    ⟨L, fun i j hij => hLtri i j hij, hLdiag, hLeq⟩

/-! ### One sweep -/

/-- One run of `backward_error.sweep` at shift `σ`, under the one-rounding model.
    `p` and `d` are the floats it holds, `e0 … e3` the relative errors of its
    four operations at each step. At step 0 the code sets `d = p`, so `e3 0 = 0`
    there; the bound is all that is needed. -/
structure SweepTrace (u : ℝ) (n : ℕ) (a b : ℕ → ℝ) (σ : ℝ) where
  p : ℕ → ℝ
  d : ℕ → ℝ
  e0 : ℕ → ℝ
  e1 : ℕ → ℝ
  e2 : ℕ → ℝ
  e3 : ℕ → ℝ
  h0 : ∀ j, |e0 j| ≤ u
  h1 : ∀ j, |e1 j| ≤ u
  h2 : ∀ j, |e2 j| ≤ u
  h3 : ∀ j, |e3 j| ≤ u
  hp : ∀ j, j < n → p j = (a j - σ) * (1 + e2 j)
  hfirst : 0 < n → d 0 = p 0 * (1 + e3 0)
  hstep : ∀ j, j + 1 < n → d (j + 1) =
    (p (j + 1) - (b j ^ 2 * (1 + e0 (j + 1)) / d j) * (1 + e1 (j + 1))) * (1 + e3 (j + 1))
  hd : ∀ j, j < n → d j ≠ 0

namespace SweepTrace

variable {u : ℝ} {n : ℕ} {a b : ℕ → ℝ} {σ : ℝ} (T : SweepTrace u n a b σ)

/-- The count `sweep` returns: negative pivots. -/
noncomputable def count : ℕ := (Finset.univ.filter fun i : Fin n => T.d i.val < 0).card

/-- Diagonal of the nearby matrix the sweep factors exactly. -/
noncomputable def aT (j : ℕ) : ℝ := σ + (a j - σ) * (1 + eta_of (T.e2 j) (T.e3 j))

/-- Its off-diagonal; entry `j` picks up its errors in step `j + 1`. -/
noncomputable def bT (j : ℕ) : ℝ :=
  b j * Real.sqrt (1 + gamma_of (T.e0 (j + 1)) (T.e1 (j + 1)) (T.e3 (j + 1)))

/-- The real number `sweep` bounds from above for row `j`. -/
noncomputable def rowBound (j : ℕ) : ℝ :=
  (2.1 * u) * |T.p j| + (2 * u) * |if 0 < j then b (j - 1) else 0|
    + (2 * u) * |if j + 1 < n then b j else 0|

/-- The nearby matrix. -/
noncomputable def nearby : Matrix (Fin n) (Fin n) ℝ := tridiag n T.aT T.bT

/-- The float pivots count the nearby matrix's eigenvalues below `σ`, exactly. -/
theorem count_eq (hu : 0 ≤ u) (hu1 : u ≤ 1 / 32) :
    T.count = (Finset.univ.filter fun i =>
      (tridiag_isHermitian n T.aT T.bT).eigenvalues i < σ).card := by
  have hfac : tridiag n T.aT T.bT - σ • (1 : Matrix (Fin n) (Fin n) ℝ) =
      lowerBidiag n (fun k => T.bT k / T.d k) * Matrix.diagonal (fun i : Fin n => T.d i.val) *
        (lowerBidiag n (fun k => T.bT k / T.d k))ᵀ := by
    refine tridiag_eq_ldl T.hd (fun hn => ?_) (fun j hj => ?_)
    · rw [T.hfirst hn, T.hp 0 hn]
      unfold aT eta_of
      ring
    · have hstep := (sweep_step_backward_bound (a := a (j + 1)) (beta := σ) (bprev := b j)
        (dprev := T.d j) hu hu1 (T.h0 (j + 1)) (T.h1 (j + 1)) (T.h2 (j + 1)) (T.h3 (j + 1))).1
      have hg := gamma_bound hu hu1 (T.h0 (j + 1)) (T.h1 (j + 1)) (T.h3 (j + 1))
      have hnn : 0 ≤ 1 + gamma_of (T.e0 (j + 1)) (T.e1 (j + 1)) (T.e3 (j + 1)) := by
        have := (abs_le.mp hg).1
        linarith
      have hsq : T.bT j ^ 2 =
          b j ^ 2 * (1 + gamma_of (T.e0 (j + 1)) (T.e1 (j + 1)) (T.e3 (j + 1))) := by
        unfold bT
        rw [mul_pow, Real.sq_sqrt hnn]
      rw [T.hstep j hj, T.hp (j + 1) hj, hstep, hsq]
      unfold aT
      ring
  refine inertia_count_below_lower (tridiag_isHermitian n T.aT T.bT) σ
    (fun i => T.d i.val) (fun i => T.hd _ i.isLt) _ (fun i j hij => ?_) (fun i => ?_) hfac
  · have hij' : i.val < j.val := hij
    rw [lowerBidiag_apply, if_neg (by omega), if_neg (by omega), add_zero]
  · rw [lowerBidiag_apply, if_pos rfl, if_neg (by omega), add_zero]

/-- Each true row sum of `A - nearby` is at most the number the sweep bounds. -/
theorem row_sum_le (hu : 0 ≤ u) (hu1 : u ≤ 1 / 32) (i : Fin n) :
    ∑ j, |(tridiag n a b - tridiag n T.aT T.bT) i j| ≤ T.rowBound i.val := by
  rw [tridiag_sub, tridiag_row_sum]
  have hoff : ∀ j, |b j - T.bT j| ≤ (2 * u) * |b j| := by
    intro j
    have hg := gamma_bound hu hu1 (T.h0 (j + 1)) (T.h1 (j + 1)) (T.h3 (j + 1))
    have hs := sqrt_one_add_sub_one_abs_le hu hu1 hg
    have heq : b j - T.bT j = -(b j *
        (Real.sqrt (1 + gamma_of (T.e0 (j + 1)) (T.e1 (j + 1)) (T.e3 (j + 1))) - 1)) := by
      unfold bT
      ring
    rw [heq, abs_neg, abs_mul, mul_comm (2 * u)]
    exact mul_le_mul_of_nonneg_left hs (abs_nonneg _)
  have hdiag : |a i.val - T.aT i.val| ≤ (2.1 * u) * |T.p i.val| := by
    have h := diag_perturbation_le (a := a i.val) (beta := σ) hu hu1 (T.h2 i.val) (T.h3 i.val)
    have heq : a i.val - T.aT i.val =
        -((a i.val - σ) * eta_of (T.e2 i.val) (T.e3 i.val)) := by
      unfold aT
      ring
    rw [heq, abs_neg, abs_mul, T.hp _ i.isLt]
    exact h
  have hprev : (if 0 < i.val then |b (i.val - 1) - T.bT (i.val - 1)| else 0)
      ≤ (2 * u) * |if 0 < i.val then b (i.val - 1) else 0| := by
    by_cases h : 0 < i.val
    · rw [if_pos h, if_pos h]
      exact hoff _
    · rw [if_neg h, if_neg h, abs_zero, mul_zero]
  have hnext : (if i.val + 1 < n then |b i.val - T.bT i.val| else 0)
      ≤ (2 * u) * |if i.val + 1 < n then b i.val else 0| := by
    by_cases h : i.val + 1 < n
    · rw [if_pos h, if_pos h]
      exact hoff _
    · rw [if_neg h, if_neg h, abs_zero, mul_zero]
  unfold rowBound
  linarith

/-- **The sweep bound.** Any `δ` above every row bound moves no eigenvalue by
    more than `δ`. -/
theorem eigenvalue_shift_le (hu : 0 ≤ u) (hu1 : u ≤ 1 / 32) {δ : ℝ}
    (hδ : ∀ j, j < n → T.rowBound j ≤ δ) (i : Fin n) :
    |(tridiag_isHermitian n a b).eigenvalues i
      - (tridiag_isHermitian n T.aT T.bT).eigenvalues i| ≤ δ := by
  haveI : Nonempty (Fin n) := ⟨i⟩
  have hE : (tridiag n a b - tridiag n T.aT T.bT).IsHermitian :=
    (tridiag_isHermitian n a b).sub (tridiag_isHermitian n T.aT T.bT)
  refine (weyl_shift (tridiag_isHermitian n a b) (tridiag_isHermitian n T.aT T.bT) i).trans ?_
  refine (l2_opNorm_le_rowSum_of_isHermitian hE).trans ?_
  exact Finset.sup'_le _ _ fun k _ => (T.row_sum_le hu hu1 k).trans (hδ _ k.isLt)

/-- The runtime number: a `δ` above every accumulated interval endpoint is above
    every row bound, once `eta ≥ 2.1 u` and `two_u ≥ 2 u`. -/
theorem rowBound_le_of_rowHi (R : OutwardModel) {eta twoU δ : ℝ}
    (heta : 2.1 * u ≤ eta) (htwo : 2 * u ≤ twoU)
    (hδ : ∀ j, j < n → R.rowHi eta twoU (T.p j) (if 0 < j then b (j - 1) else 0)
      (if j + 1 < n then b j else 0) ≤ δ) :
    ∀ j, j < n → T.rowBound j ≤ δ := by
  intro j hj
  have h1 := R.le_rowHi eta twoU (T.p j) (if 0 < j then b (j - 1) else 0)
    (if j + 1 < n then b j else 0)
  have h2 := mul_le_mul_of_nonneg_right heta (abs_nonneg (T.p j))
  have h3 := mul_le_mul_of_nonneg_right htwo (abs_nonneg (if 0 < j then b (j - 1) else 0))
  have h4 := mul_le_mul_of_nonneg_right htwo (abs_nonneg (if j + 1 < n then b j else 0))
  have h5 := hδ j hj
  unfold rowBound
  linarith

end SweepTrace

/-! ### Two sweeps -/

/-- **The bracketing count.** Two sweeps, at `σlo` and `σhi`, whose distances
    from `β` are at least their own runtime bounds. If their counts agree, that
    count is the number of eigenvalues of the original matrix below `β`. This is
    the `return low.count` branch of `backward_error._bracket_count`. -/
theorem sweep_bracket_count {u : ℝ} {n : ℕ} {a b : ℕ → ℝ} {β σlo σhi δlo δhi : ℝ}
    (hu : 0 ≤ u) (hu1 : u ≤ 1 / 32)
    (Tlo : SweepTrace u n a b σlo) (Thi : SweepTrace u n a b σhi)
    (hlo : ∀ j, j < n → Tlo.rowBound j ≤ δlo) (hhi : ∀ j, j < n → Thi.rowBound j ≤ δhi)
    (hmlo : δlo ≤ β - σlo) (hmhi : δhi ≤ σhi - β)
    (hagree : Tlo.count = Thi.count) :
    (Finset.univ.filter fun i => (tridiag_isHermitian n a b).eigenvalues i < β).card
      = Tlo.count := by
  apply le_antisymm
  · rw [hagree, Thi.count_eq hu hu1]
    refine Finset.card_le_card fun i hi => ?_
    rw [Finset.mem_filter] at hi ⊢
    refine ⟨hi.1, ?_⟩
    have h := (abs_le.mp (Thi.eigenvalue_shift_le hu hu1 hhi i)).1
    linarith [hi.2]
  · rw [Tlo.count_eq hu hu1]
    refine Finset.card_le_card fun i hi => ?_
    rw [Finset.mem_filter] at hi ⊢
    refine ⟨hi.1, ?_⟩
    have h := (abs_le.mp (Tlo.eigenvalue_shift_le hu hu1 hlo i)).2
    linarith [hi.2]

/-- The same, stated on the interval endpoints `sweep` accumulates. -/
theorem sweep_bracket_count_runtime (R : OutwardModel)
    {u : ℝ} {n : ℕ} {a b : ℕ → ℝ} {β σlo σhi δlo δhi eta twoU : ℝ}
    (hu : 0 ≤ u) (hu1 : u ≤ 1 / 32) (heta : 2.1 * u ≤ eta) (htwo : 2 * u ≤ twoU)
    (Tlo : SweepTrace u n a b σlo) (Thi : SweepTrace u n a b σhi)
    (hlo : ∀ j, j < n → R.rowHi eta twoU (Tlo.p j) (if 0 < j then b (j - 1) else 0)
      (if j + 1 < n then b j else 0) ≤ δlo)
    (hhi : ∀ j, j < n → R.rowHi eta twoU (Thi.p j) (if 0 < j then b (j - 1) else 0)
      (if j + 1 < n then b j else 0) ≤ δhi)
    (hmlo : δlo ≤ β - σlo) (hmhi : δhi ≤ σhi - β)
    (hagree : Tlo.count = Thi.count) :
    (Finset.univ.filter fun i => (tridiag_isHermitian n a b).eigenvalues i < β).card
      = Tlo.count :=
  sweep_bracket_count hu hu1 Tlo Thi (Tlo.rowBound_le_of_rowHi R heta htwo hlo)
    (Thi.rowBound_le_of_rowHi R heta htwo hhi) hmlo hmhi hagree

end Certkit

-- Prints what the final theorem rests on. A clean result is exactly
-- `propext`, `Classical.choice`, `Quot.sound`; `sorryAx` would mean a hole.
#print axioms Certkit.sweep_bracket_count_runtime
