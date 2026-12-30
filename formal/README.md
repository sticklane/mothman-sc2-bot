# Mothman Formal Verification Proofs (Lean 4)

Machine-checked Lean 4 theorems verifying the core control-plane, economy,
combat-batching, and rally-rate invariants of the Rust runtime (`crates/mothman`).

## Modules

- `MothmanProofs/Arbitration.lean`: Single Primary Owner Per Tick (Invariant #1),
  recovery protection, `OwnedDecision`/`decide` equivalence, queue append
  causality, and sliding-window APM/EPM/burst budget conservation.
- `MothmanProofs/Economy.lean`: Resource conservation and zero underflow,
  monotonic `Escrow` deadline prefix protection, slot and exclusive-producer
  mutual exclusion, upgrade uniqueness, and 0.5-supply Zerg conservation.
- `MothmanProofs/Batching.lean`: Exact point-spell coordinate preservation
  (Invariant #4 / B1), Archon merge minimum-2 safety, front-throttle
  high-priority preservation and cap bounds (Invariant #1 / B5), and typed
  `OrderTarget` mutual exclusion / nonzero unit tag / wire roundtrip soundness.
- `MothmanProofs/Rally.lean`: Pre-5:00 opening neutrality, constrained building
  exclusion, 48-loop per-building cooldown spacing, and per-minute rally cap.

## Verification

```bash
make verify-formal
```

Or run directly:

```bash
cd formal && lake build
cargo test --offline --locked --manifest-path crates/mothman/Cargo.toml --test formal_invariants --features pro-hybrid
```

## Kani CBMC Direct Rust Proofs

Direct symbolic model-checking proofs over the Rust source (`crates/mothman/src/kani_proofs.rs`, compiled only under `#[cfg(kani)]` so standard offline Cargo builds remain zero-new-deps):

```bash
make verify-kani
```

Proves 8 harnesses covering `arbitration::decide`/`can_append`/`can_recall`, `economy::Resources` conservation/no-underflow, `economy::Escrow` monotonicity/surplus protection, `ids` validated constructors (`UnitTag`, `AbilityId`, `FinitePoint`, `FiniteCamera`), `world::Order`/`OrderTarget` mutual exclusion and wire roundtrip, `ValidatedAction` roundtrip, `pro_policy::BatchOrder` B1 point-spell preservation, and `deterministic_sample` in-bounds safety.
