#![forbid(unsafe_code)]

pub mod actions;
pub mod arbitration;
pub mod books;
pub mod camera;
pub mod defense;
pub mod economy;
pub mod engagement;
pub mod features;
pub mod ids;
pub mod local;
pub mod neural;
pub mod owm;
pub mod perception;
pub mod profiles;
pub mod runtime;
pub mod scheduler;
pub mod tactics;
pub mod transport;
pub mod world;

#[cfg(kani)]
mod kani_proofs;
