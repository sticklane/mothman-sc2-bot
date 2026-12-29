//! Shared local game services. Both the opening drills and full games
//! use the same producer reservations, placement queries and worker recovery.
pub mod building;
mod creep_layout;
pub mod goals;
pub mod horizon;
pub mod income;
pub mod macro_meta;
pub mod map_graph;
pub mod mining;
pub mod observation;
pub mod ops_pointer;
pub mod production;
pub mod transport;
pub mod wall;
pub mod warp;
