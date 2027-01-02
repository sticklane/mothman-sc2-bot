//! 2.5-second looped graph-attention operational pointer model (`pro-ops-pointer-v1|v2|v3|v4`).
//!
//! Operates strictly on fog-of-war-only `MapGraph` features (`node_feats [16, 28|32]`,
//! `global_feats [22]`, `node_mask [16]`, optional `edge_feats [16, 16, 6]`) matching
//! `pro_ops_extract.py` 1:1. Strict no-op before `OPS_POINTER_MIN_TICK` (6720 = 5:00) on
//! explicit opening books, or `OPS_POINTER_EARLY_MIN_TICK_V3` (1344 = 1:00) for v3/v4 matchplay.

use crate::local::macro_meta::{
    NUM_MATCHUPS, NUM_PHASE_BUCKETS, matchup_index_from_onehot, phase_bucket_from_log_tick,
};
use crate::local::map_graph::{
    GF_MATCHUP_TVT, MAX_MAP_NODES, OPS_EDGE_FEAT_DIM_V4, OPS_GLOBAL_FEAT_DIM,
    OPS_GLOBAL_FEAT_DIM_V2, OPS_GLOBAL_FEAT_DIM_V3, OPS_GLOBAL_FEAT_DIM_V6, OPS_GLOBAL_FEAT_DIM_V7,
    OPS_NODE_FEAT_DIM, OPS_NODE_FEAT_DIM_V2, OPS_NODE_FEAT_DIM_V3, OPS_NODE_FEAT_DIM_V4,
    OPS_NODE_FEAT_DIM_V5, OPS_NODE_FEAT_DIM_V7,
};
use serde::Deserialize;
use std::env;
use std::fs;
use std::path::Path;
use std::sync::Arc;

pub const OPS_POINTER_SCHEMA: u32 = 1;
pub const OPS_POINTER_SCHEMA_V2: u32 = 2;
pub const OPS_POINTER_SCHEMA_V3: u32 = 3;
pub const OPS_POINTER_SCHEMA_V4: u32 = 4;
pub const OPS_POINTER_SCHEMA_V5: u32 = 5;
pub const OPS_POINTER_SCHEMA_V6: u32 = 6;
pub const OPS_POINTER_SCHEMA_V7: u32 = 7;
pub const OPS_POINTER_NAME: &str = "pro-ops-pointer-v1";
pub const OPS_POINTER_NAME_V2: &str = "pro-ops-pointer-v2";
pub const OPS_POINTER_NAME_V3: &str = "pro-ops-pointer-v3";
pub const OPS_POINTER_NAME_V4: &str = "pro-ops-pointer-v4";
pub const OPS_POINTER_NAME_V5: &str = "pro-ops-pointer-v5";
pub const OPS_POINTER_NAME_V6: &str = "pro-ops-pointer-v6";
pub const OPS_POINTER_NAME_V7: &str = "pro-ops-pointer-v7";
pub const OPS_POINTER_STEP_LOOPS: u32 = 56;
pub const OPS_POINTER_MIN_TICK: u32 = 6720; // 5:00 - strict opening guard
pub const OPS_POINTER_EARLY_MIN_TICK: u32 = 2688; // 2:00 - exact v2 training start tick
pub const OPS_POINTER_EARLY_MIN_TICK_V3: u32 = 1344; // 1:00 - exact v3 training start tick
pub const NUM_OPS_TASKS: usize = 6;
pub const NUM_OPS_TASKS_V2: usize = 8;
pub const NUM_REINFORCE_MODES: usize = 3;

pub const TASK_MAIN_PUSH: usize = 0;
pub const TASK_FLANK_BACKSTAB: usize = 1;
pub const TASK_RUNBY_TARGET: usize = 2;
pub const TASK_RALLY_HUB: usize = 3;
pub const TASK_DEFEND_ANCHOR: usize = 4;
pub const TASK_SPOT_TARGET: usize = 5;
pub const TASK_ACTIVE_RECON_TARGET: usize = 6;
pub const TASK_NEXT_EXPAND_OR_ANCHOR: usize = 7;

pub const REINFORCE_STREAM: u8 = 0;
pub const REINFORCE_BATCH_HOLD: u8 = 1;
pub const REINFORCE_DIVERT_HOME: u8 = 2;

const LN_EPS: f32 = 1e-5;

#[derive(Clone, Debug, Deserialize)]
struct LinearLayer {
    w: Vec<Vec<f32>>,
    b: Vec<f32>,
}

impl LinearLayer {
    fn apply(&self, x: &[f32]) -> Vec<f32> {
        self.w
            .iter()
            .zip(&self.b)
            .map(|(row, &bias)| row.iter().zip(x).fold(bias, |acc, (&w, &v)| acc + w * v))
            .collect()
    }
}

#[derive(Clone, Debug, Deserialize)]
struct LayerNormParams {
    w: Vec<f32>,
    b: Vec<f32>,
}

impl LayerNormParams {
    fn apply_in_place(&self, x: &mut [f32], eps: f32) {
        let n = x.len() as f32;
        if n <= 0.0 {
            return;
        }
        let mean = x.iter().copied().sum::<f32>() / n;
        let var = x
            .iter()
            .map(|&v| {
                let d = v - mean;
                d * d
            })
            .sum::<f32>()
            / n;
        let inv_std = 1.0 / (var + eps).sqrt();
        for ((v, &g), &b) in x.iter_mut().zip(&self.w).zip(&self.b) {
            *v = (*v - mean) * inv_std * g + b;
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Deserialize)]
pub struct OpsPointerDims {
    pub d: usize,
    pub n_heads: usize,
    pub ff_dim: usize,
    pub loop_steps: usize,
    pub reinforce_h: usize,
    #[serde(default)]
    pub edge_h: usize,
}

#[derive(Clone, Debug, Deserialize)]
pub struct OpsPointerNorm {
    pub node_mean: Vec<f32>,
    pub node_inv_std: Vec<f32>,
    pub global_mean: Vec<f32>,
    pub global_inv_std: Vec<f32>,
}

#[derive(Clone, Debug, Deserialize)]
struct OpsPointerWeights {
    node_fc: LinearLayer,
    node_ln: LayerNormParams,
    attn_ln: LayerNormParams,
    attn_qkv: LinearLayer,
    attn_proj: LinearLayer,
    ffn_ln: LayerNormParams,
    ffn_fc1: LinearLayer,
    ffn_fc2: LinearLayer,
    #[serde(default)]
    step_emb: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    edge_fc1: Option<LinearLayer>,
    #[serde(default)]
    edge_fc2: Option<LinearLayer>,
    pointer_head: LinearLayer,
    reinforce_fc: LinearLayer,
    reinforce_ln: LayerNormParams,
    reinforce_head: LinearLayer,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct OpsPointerCalibration {
    pub pointer_temps: Vec<f32>,
    pub reinforce_temp: f32,
    #[serde(default)]
    pub phase_pointer_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub phase_reinforce_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub matchup_pointer_temps: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_reinforce_temps: Option<Vec<f32>>,
    #[serde(default)]
    pub matchup_pointer_calibrated_thresholds: Option<Vec<Vec<f32>>>,
    #[serde(default)]
    pub matchup_reinforce_base_rates: Option<Vec<Vec<f32>>>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct OpsPointerBundle {
    pub schema: u32,
    pub name: String,
    pub step_loops: u32,
    pub max_nodes: usize,
    pub node_feat_dim: usize,
    pub global_feat_dim: usize,
    #[serde(default)]
    pub edge_feat_dim: usize,
    #[serde(default)]
    pub node_feature_names: Vec<String>,
    #[serde(default)]
    pub global_feature_names: Vec<String>,
    #[serde(default)]
    pub edge_feature_names: Vec<String>,
    #[serde(default)]
    pub task_names: Vec<String>,
    #[serde(default)]
    pub reinforce_names: Vec<String>,
    #[serde(default)]
    pub matchup_names: Vec<String>,
    pub dims: OpsPointerDims,
    pub norm: OpsPointerNorm,
    weights: OpsPointerWeights,
    pub calibration: OpsPointerCalibration,
}

#[derive(Clone, Debug)]
pub struct OpsPointerOutput {
    pub node_logits: Vec<[f32; MAX_MAP_NODES]>,
    pub node_probs: Vec<[f32; MAX_MAP_NODES]>,
    pub reinforce_logits: [f32; NUM_REINFORCE_MODES],
    pub reinforce_probs: [f32; NUM_REINFORCE_MODES],
}

impl OpsPointerBundle {
    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let bundle: Self =
            serde_json::from_str(raw).map_err(|e| format!("invalid ops_pointer JSON: {e}"))?;
        bundle.validate()?;
        Ok(bundle)
    }

    pub fn from_file(path: &Path) -> Result<(Self, String), String> {
        let bytes = fs::read(path)
            .map_err(|e| format!("failed to read ops_pointer {}: {e}", path.display()))?;
        let text = String::from_utf8(bytes.clone())
            .map_err(|e| format!("ops_pointer {} not UTF-8: {e}", path.display()))?;
        let bundle = Self::from_json_str(&text)?;
        Ok((bundle, crate::local::macro_meta::sha256_hex_pub(&bytes)))
    }

    pub fn num_tasks(&self) -> usize {
        self.weights.pointer_head.b.len()
    }

    pub fn validate(&self) -> Result<(), String> {
        let valid_header = (self.schema == OPS_POINTER_SCHEMA && self.name == OPS_POINTER_NAME)
            || (self.schema == OPS_POINTER_SCHEMA_V2 && self.name == OPS_POINTER_NAME_V2)
            || (self.schema == OPS_POINTER_SCHEMA_V3 && self.name == OPS_POINTER_NAME_V3)
            || (self.schema == OPS_POINTER_SCHEMA_V4 && self.name == OPS_POINTER_NAME_V4)
            || (self.schema == OPS_POINTER_SCHEMA_V5 && self.name == OPS_POINTER_NAME_V5)
            || (self.schema == OPS_POINTER_SCHEMA_V6 && self.name == OPS_POINTER_NAME_V6)
            || (self.schema == OPS_POINTER_SCHEMA_V7 && self.name == OPS_POINTER_NAME_V7);
        if !valid_header {
            return Err(format!(
                "unsupported ops_pointer schema={} name={}",
                self.schema, self.name
            ));
        }
        if self.max_nodes != MAX_MAP_NODES {
            return Err(format!(
                "expected max_nodes={MAX_MAP_NODES}, got {}",
                self.max_nodes
            ));
        }
        if self.node_feat_dim == 0
            || self.node_feat_dim > OPS_NODE_FEAT_DIM_V7
            || self.global_feat_dim == 0
            || self.global_feat_dim > OPS_GLOBAL_FEAT_DIM_V7
        {
            return Err(format!(
                "unsupported ops_pointer feat dims node={} global={}",
                self.node_feat_dim, self.global_feat_dim
            ));
        }
        let expected_tasks = if self.schema >= OPS_POINTER_SCHEMA_V2 {
            NUM_OPS_TASKS_V2
        } else {
            NUM_OPS_TASKS
        };
        if self.calibration.pointer_temps.len() != expected_tasks {
            return Err(format!(
                "ops_pointer pointer_temps len {} != {expected_tasks}",
                self.calibration.pointer_temps.len()
            ));
        }
        if self.norm.node_mean.len() != self.node_feat_dim
            || self.norm.node_inv_std.len() != self.node_feat_dim
            || self.norm.global_mean.len() != self.global_feat_dim
            || self.norm.global_inv_std.len() != self.global_feat_dim
        {
            return Err("ops_pointer norm length mismatch".into());
        }
        let d = self.dims.d;
        let nh = self.dims.n_heads;
        let ff = self.dims.ff_dim;
        let rh = self.dims.reinforce_h;
        if d == 0
            || nh == 0
            || !d.is_multiple_of(nh)
            || ff == 0
            || rh == 0
            || self.dims.loop_steps == 0
        {
            return Err("ops_pointer invalid dims".into());
        }
        let w = &self.weights;
        let ok_lin = |l: &LinearLayer, out: usize, inp: usize| {
            l.w.len() == out && l.b.len() == out && l.w.iter().all(|r| r.len() == inp)
        };
        let ok_ln = |l: &LayerNormParams, dim: usize| l.w.len() == dim && l.b.len() == dim;
        let node_in = self.node_feat_dim + self.global_feat_dim;
        let reinf_in = 2 * d + self.global_feat_dim;
        if !ok_lin(&w.node_fc, d, node_in)
            || !ok_ln(&w.node_ln, d)
            || !ok_ln(&w.attn_ln, d)
            || !ok_lin(&w.attn_qkv, 3 * d, d)
            || !ok_lin(&w.attn_proj, d, d)
            || !ok_ln(&w.ffn_ln, d)
            || !ok_lin(&w.ffn_fc1, ff, d)
            || !ok_lin(&w.ffn_fc2, d, ff)
            || !ok_lin(&w.pointer_head, expected_tasks, 2 * d)
            || !ok_lin(&w.reinforce_fc, rh, reinf_in)
            || !ok_ln(&w.reinforce_ln, rh)
            || !ok_lin(&w.reinforce_head, NUM_REINFORCE_MODES, rh)
        {
            return Err("ops_pointer weight matrix shape mismatch".into());
        }
        if let Some(se) = &w.step_emb
            && (se.len() < self.dims.loop_steps || se.iter().any(|r| r.len() != d))
        {
            return Err("ops_pointer step_emb shape mismatch".into());
        }
        if self.schema >= OPS_POINTER_SCHEMA_V4 {
            let expected_nf_dim = if self.schema >= OPS_POINTER_SCHEMA_V7 {
                OPS_NODE_FEAT_DIM_V7
            } else if self.schema >= OPS_POINTER_SCHEMA_V5 {
                OPS_NODE_FEAT_DIM_V5
            } else {
                OPS_NODE_FEAT_DIM_V4
            };
            let expected_gf_dim = if self.schema >= OPS_POINTER_SCHEMA_V7 {
                OPS_GLOBAL_FEAT_DIM_V7
            } else if self.schema >= OPS_POINTER_SCHEMA_V6 {
                OPS_GLOBAL_FEAT_DIM_V6
            } else {
                OPS_GLOBAL_FEAT_DIM_V3
            };
            if self.node_feat_dim != expected_nf_dim
                || self.global_feat_dim != expected_gf_dim
                || self.edge_feat_dim != OPS_EDGE_FEAT_DIM_V4
                || self.dims.edge_h == 0
            {
                return Err(format!(
                    "ops_pointer v{} invalid dims node={} global={} edge={} edge_h={}",
                    self.schema,
                    self.node_feat_dim,
                    self.global_feat_dim,
                    self.edge_feat_dim,
                    self.dims.edge_h
                ));
            }
            let (Some(e1), Some(e2)) = (&w.edge_fc1, &w.edge_fc2) else {
                return Err("ops_pointer v4 missing edge_fc1/edge_fc2 weights".into());
            };
            if !ok_lin(e1, self.dims.edge_h, self.edge_feat_dim)
                || !ok_lin(e2, nh, self.dims.edge_h)
            {
                return Err("ops_pointer v4 edge_fc1/edge_fc2 shape mismatch".into());
            }
            let ok_pt = self
                .calibration
                .phase_pointer_temps
                .as_ref()
                .is_some_and(|m| {
                    m.len() == NUM_PHASE_BUCKETS
                        && m.iter().all(|r| {
                            r.len() == expected_tasks && r.iter().all(|&t| t.is_finite() && t > 0.0)
                        })
                });
            let ok_rt = self
                .calibration
                .phase_reinforce_temps
                .as_ref()
                .is_some_and(|v| {
                    v.len() == NUM_PHASE_BUCKETS && v.iter().all(|&t| t.is_finite() && t > 0.0)
                });
            if !ok_pt || !ok_rt {
                return Err("ops_pointer v4 phase calibration invalid".into());
            }
            if self.schema >= OPS_POINTER_SCHEMA_V6 {
                let cal = &self.calibration;
                let ok_mu_pt = cal.matchup_pointer_temps.as_ref().is_some_and(|m| {
                    m.len() == NUM_MATCHUPS
                        && m.iter().all(|r| {
                            r.len() == expected_tasks && r.iter().all(|&t| t.is_finite() && t > 0.0)
                        })
                });
                let ok_mu_rt = cal.matchup_reinforce_temps.as_ref().is_some_and(|v| {
                    v.len() == NUM_MATCHUPS && v.iter().all(|&t| t.is_finite() && t > 0.0)
                });
                let ok_mu_thr = cal
                    .matchup_pointer_calibrated_thresholds
                    .as_ref()
                    .is_some_and(|m| {
                        m.len() == NUM_MATCHUPS
                            && m.iter().all(|r| {
                                r.len() == expected_tasks
                                    && r.iter().all(|&x| x.is_finite() && (0.0..=1.0).contains(&x))
                            })
                    });
                let ok_mu_rbr = cal.matchup_reinforce_base_rates.as_ref().is_some_and(|m| {
                    m.len() == NUM_MATCHUPS
                        && m.iter().all(|r| {
                            r.len() == NUM_REINFORCE_MODES
                                && r.iter().all(|&x| x.is_finite() && (0.0..=1.0).contains(&x))
                        })
                });
                if !ok_mu_pt || !ok_mu_rt || !ok_mu_thr || !ok_mu_rbr {
                    return Err("ops_pointer v6 matchup calibration metadata invalid".into());
                }
            }
        }
        Ok(())
    }

    /// Exact pure-Rust forward pass matching Contract D (`v1`, 26/12/6) within < 1e-4.
    pub fn forward(
        &self,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerOutput {
        self.forward_generic(node_feats, global_feats, node_mask, None)
    }

    /// Exact pure-Rust forward pass matching W11-v3.1 (`v2`, 27/14/8; also backward-compatible
    /// with `v1` bundles by reading their leading `node_feat_dim`/`global_feat_dim`).
    pub fn forward_v2(
        &self,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V2],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerOutput {
        self.forward_generic(node_feats, global_feats, node_mask, None)
    }

    /// Exact pure-Rust forward pass matching W16-v3.6 (`v3`, 28/22/8; backward-compatible with
    /// `v1`/`v2` bundles by reading their leading `node_feat_dim`/`global_feat_dim`).
    pub fn forward_v3(
        &self,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V3]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerOutput {
        self.forward_generic(node_feats, global_feats, node_mask, None)
    }

    /// Exact pure-Rust forward pass matching W21 (`v4`, 32/22/8 + 6d pairwise spatial edge bias;
    /// backward-compatible with `v1`/`v2`/`v3` bundles).
    pub fn forward_v4(
        &self,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V4]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerOutput {
        self.forward_generic(node_feats, global_feats, node_mask, Some(edge_feats))
    }

    /// Exact pure-Rust forward pass matching W29 (`v5`, 38/22/8 + 6d pairwise spatial edge bias;
    /// backward-compatible with `v1`..`v4` bundles).
    pub fn forward_v5(
        &self,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerOutput {
        self.forward_generic(node_feats, global_feats, node_mask, Some(edge_feats))
    }

    /// Exact pure-Rust forward pass matching W32/W33 (`v6`, 38/31/8 + 6d pairwise spatial edge
    /// bias + canonical 9-way matchup calibration; backward-compatible with `v1..v5` bundles).
    pub fn forward_v6(
        &self,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V6],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerOutput {
        self.forward_generic(node_feats, global_feats, node_mask, Some(edge_feats))
    }

    /// Exact pure-Rust forward pass matching W34/W35 (`v7`, 45/39/8 + 6d pairwise spatial edge
    /// bias + O-A/O-B/O-C features + 9-way matchup calibration; backward-compatible with `v1..v6`).
    pub fn forward_v7(
        &self,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V7],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerOutput {
        self.forward_generic(node_feats, global_feats, node_mask, Some(edge_feats))
    }

    fn forward_generic<const NF: usize, const GF: usize>(
        &self,
        node_feats: &[[f32; NF]; MAX_MAP_NODES],
        global_feats: &[f32; GF],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: Option<&[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES]>,
    ) -> OpsPointerOutput {
        let d = self.dims.d;
        let nh = self.dims.n_heads;
        let hd = d / nh;
        let nf_dim = self.node_feat_dim;
        let gf_dim = self.global_feat_dim;
        let n_tasks = self.num_tasks();
        let w = &self.weights;

        let mut xg = vec![0.0_f32; gf_dim];
        for (k, slot) in xg.iter_mut().enumerate().take(gf_dim) {
            let raw = global_feats.get(k).copied().unwrap_or(0.0);
            let v = if raw.is_finite() { raw } else { 0.0 };
            *slot = (v - self.norm.global_mean[k]) * self.norm.global_inv_std[k];
        }

        let valid: [bool; MAX_MAP_NODES] = std::array::from_fn(|i| node_mask[i] > 0.5);
        let mut x_inj: Vec<Vec<f32>> = vec![vec![0.0_f32; d]; MAX_MAP_NODES];
        let mut concat_buf = vec![0.0_f32; nf_dim + gf_dim];
        for i in 0..MAX_MAP_NODES {
            if !valid[i] {
                continue;
            }
            for (k, slot) in concat_buf.iter_mut().enumerate().take(nf_dim) {
                let raw = node_feats[i].get(k).copied().unwrap_or(0.0);
                let v = if raw.is_finite() { raw } else { 0.0 };
                *slot = (v - self.norm.node_mean[k]) * self.norm.node_inv_std[k];
            }
            concat_buf[nf_dim..].copy_from_slice(&xg);
            let mut z = w.node_fc.apply(&concat_buf);
            w.node_ln.apply_in_place(&mut z, LN_EPS);
            for v in &mut z {
                *v = v.max(0.0);
            }
            x_inj[i] = z;
        }
        let mut h = x_inj.clone();

        // Precompute W21 v4 pairwise spatial attention bias B_ij [16, 16, n_heads] once.
        let edge_bias: Option<Vec<Vec<Vec<f32>>>> = if self.edge_feat_dim > 0
            && let (Some(ef), Some(e1), Some(e2)) = (edge_feats, &w.edge_fc1, &w.edge_fc2)
        {
            let mut bias = vec![vec![vec![0.0_f32; nh]; MAX_MAP_NODES]; MAX_MAP_NODES];
            let mut e_buf = [0.0_f32; OPS_EDGE_FEAT_DIM_V4];
            for i in 0..MAX_MAP_NODES {
                if !valid[i] {
                    continue;
                }
                for j in 0..MAX_MAP_NODES {
                    if !valid[j] {
                        continue;
                    }
                    for k in 0..OPS_EDGE_FEAT_DIM_V4 {
                        let v = ef[i][j][k];
                        e_buf[k] = if v.is_finite() { v } else { 0.0 };
                    }
                    let mut eh = e1.apply(&e_buf[..self.edge_feat_dim]);
                    for v in &mut eh {
                        *v = v.max(0.0);
                    }
                    bias[i][j] = e2.apply(&eh);
                }
            }
            Some(bias)
        } else {
            None
        };

        let inv_sqrt_hd = 1.0 / (hd as f32).sqrt();
        for step in 0..self.dims.loop_steps {
            // Compute Q, K, V for valid nodes.
            let mut q = vec![vec![0.0_f32; d]; MAX_MAP_NODES];
            let mut k_mat = vec![vec![0.0_f32; d]; MAX_MAP_NODES];
            let mut v_mat = vec![vec![0.0_f32; d]; MAX_MAP_NODES];
            for i in 0..MAX_MAP_NODES {
                if !valid[i] {
                    continue;
                }
                let mut u = vec![0.0_f32; d];
                for c in 0..d {
                    let se = w.step_emb.as_ref().map_or(0.0, |emb| emb[step][c]);
                    u[c] = h[i][c] + x_inj[i][c] + se;
                }
                w.attn_ln.apply_in_place(&mut u, LN_EPS);
                let qkv = w.attn_qkv.apply(&u);
                q[i].copy_from_slice(&qkv[0..d]);
                k_mat[i].copy_from_slice(&qkv[d..2 * d]);
                v_mat[i].copy_from_slice(&qkv[2 * d..3 * d]);
            }

            // Multi-head scaled dot-product attention over valid keys j.
            let mut attn_out = vec![vec![0.0_f32; d]; MAX_MAP_NODES];
            for i in 0..MAX_MAP_NODES {
                if !valid[i] {
                    continue;
                }
                let mut ctx = vec![0.0_f32; d];
                for m in 0..nh {
                    let off = m * hd;
                    let mut scores = [-1e9_f32; MAX_MAP_NODES];
                    let mut max_s = f32::NEG_INFINITY;
                    for j in 0..MAX_MAP_NODES {
                        if !valid[j] {
                            continue;
                        }
                        let mut dot = 0.0_f32;
                        for c in 0..hd {
                            dot += q[i][off + c] * k_mat[j][off + c];
                        }
                        let mut s = dot * inv_sqrt_hd;
                        if let Some(eb) = &edge_bias {
                            s += eb[i][j][m];
                        }
                        scores[j] = s;
                        if s > max_s {
                            max_s = s;
                        }
                    }
                    let mut probs = [0.0_f32; MAX_MAP_NODES];
                    let mut sum_e = 0.0_f32;
                    for j in 0..MAX_MAP_NODES {
                        if valid[j] {
                            let e = (scores[j] - max_s).exp();
                            probs[j] = e;
                            sum_e += e;
                        }
                    }
                    if sum_e > 0.0 {
                        let inv = 1.0 / sum_e;
                        for j in 0..MAX_MAP_NODES {
                            if valid[j] {
                                let p = probs[j] * inv;
                                for c in 0..hd {
                                    ctx[off + c] += p * v_mat[j][off + c];
                                }
                            }
                        }
                    }
                }
                attn_out[i] = w.attn_proj.apply(&ctx);
            }

            // Residual + Pre-LN FFN on valid nodes.
            for i in 0..MAX_MAP_NODES {
                if !valid[i] {
                    continue;
                }
                for c in 0..d {
                    h[i][c] += attn_out[i][c];
                }
                let mut u_ff = h[i].clone();
                w.ffn_ln.apply_in_place(&mut u_ff, LN_EPS);
                let mut mid = w.ffn_fc1.apply(&u_ff);
                for v in &mut mid {
                    *v = v.max(0.0);
                }
                let delta = w.ffn_fc2.apply(&mid);
                for c in 0..d {
                    h[i][c] += delta[c];
                }
            }
        }

        // Readout ONCE after final loop:
        // 1. Per-node pointer heads (with direct x_inj[i] skip).
        let mut node_logits = vec![[-1e9_f32; MAX_MAP_NODES]; n_tasks];
        let mut node_probs = vec![[0.0_f32; MAX_MAP_NODES]; n_tasks];
        let mut ptr_in = vec![0.0_f32; 2 * d];
        for i in 0..MAX_MAP_NODES {
            if !valid[i] {
                continue;
            }
            ptr_in[0..d].copy_from_slice(&h[i]);
            ptr_in[d..2 * d].copy_from_slice(&x_inj[i]);
            let logits = w.pointer_head.apply(&ptr_in);
            for t in 0..n_tasks {
                node_logits[t][i] = logits[t];
            }
        }
        let pb = phase_bucket_from_log_tick(global_feats.get(6).copied().unwrap_or(0.0));
        let mu = if self.schema >= OPS_POINTER_SCHEMA_V6
            && global_feats.len() >= OPS_GLOBAL_FEAT_DIM_V6
        {
            matchup_index_from_onehot(&global_feats[GF_MATCHUP_TVT..OPS_GLOBAL_FEAT_DIM_V6])
        } else {
            None
        };
        let p_temps = self
            .calibration
            .phase_pointer_temps
            .as_ref()
            .and_then(|m| m.get(pb))
            .unwrap_or(&self.calibration.pointer_temps);
        for t in 0..n_tasks {
            let mut temp = p_temps[t];
            if let Some(m) = mu
                && let Some(mt) = self
                    .calibration
                    .matchup_pointer_temps
                    .as_ref()
                    .and_then(|mat| mat.get(m))
                    .and_then(|row| row.get(t).copied())
            {
                temp *= mt;
            }
            temp = temp.max(1e-4);
            let mut max_l = f32::NEG_INFINITY;
            for i in 0..MAX_MAP_NODES {
                if valid[i] {
                    let s = node_logits[t][i] / temp;
                    if s > max_l {
                        max_l = s;
                    }
                }
            }
            if max_l.is_finite() {
                let mut sum = 0.0_f32;
                for i in 0..MAX_MAP_NODES {
                    if valid[i] {
                        let e = (node_logits[t][i] / temp - max_l).exp();
                        node_probs[t][i] = e;
                        sum += e;
                    }
                }
                if sum > 0.0 {
                    let inv = 1.0 / sum;
                    for p in &mut node_probs[t] {
                        *p *= inv;
                    }
                }
            }
        }

        // 2. Global reinforce head (masked mean + max pool + xg).
        let mut h_mean = vec![0.0_f32; d];
        let mut h_max = vec![f32::NEG_INFINITY; d];
        let mut valid_cnt = 0usize;
        for i in 0..MAX_MAP_NODES {
            if !valid[i] {
                continue;
            }
            valid_cnt += 1;
            for c in 0..d {
                h_mean[c] += h[i][c];
                if h[i][c] > h_max[c] {
                    h_max[c] = h[i][c];
                }
            }
        }
        if valid_cnt > 0 {
            let inv = 1.0 / valid_cnt as f32;
            for v in &mut h_mean {
                *v *= inv;
            }
        } else {
            h_max.fill(0.0);
        }
        let mut reinf_in = Vec::with_capacity(2 * d + gf_dim);
        reinf_in.extend_from_slice(&h_mean);
        reinf_in.extend_from_slice(&h_max);
        reinf_in.extend_from_slice(&xg);
        let mut hr = w.reinforce_fc.apply(&reinf_in);
        w.reinforce_ln.apply_in_place(&mut hr, LN_EPS);
        for v in &mut hr {
            *v = v.max(0.0);
        }
        let rl_vec = w.reinforce_head.apply(&hr);
        let reinforce_logits = [rl_vec[0], rl_vec[1], rl_vec[2]];
        let mut r_temp = self
            .calibration
            .phase_reinforce_temps
            .as_ref()
            .and_then(|v| v.get(pb).copied())
            .unwrap_or(self.calibration.reinforce_temp);
        if let Some(m) = mu
            && let Some(mt) = self
                .calibration
                .matchup_reinforce_temps
                .as_ref()
                .and_then(|v| v.get(m).copied())
        {
            r_temp *= mt;
        }
        r_temp = r_temp.max(1e-4);
        let max_r = reinforce_logits
            .iter()
            .copied()
            .fold(f32::NEG_INFINITY, f32::max);
        let mut reinforce_probs = [0.0_f32; NUM_REINFORCE_MODES];
        let mut r_sum = 0.0_f32;
        for k in 0..NUM_REINFORCE_MODES {
            let e = ((reinforce_logits[k] - max_r) / r_temp).exp();
            reinforce_probs[k] = e;
            r_sum += e;
        }
        if r_sum > 0.0 {
            for p in &mut reinforce_probs {
                *p /= r_sum;
            }
        }

        OpsPointerOutput {
            node_logits,
            node_probs,
            reinforce_logits,
            reinforce_probs,
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct OpsPointerAdvice {
    pub active: bool,
    pub main_push_node: Option<usize>,
    pub main_push_prob: f32,
    pub flank_backstab_node: Option<usize>,
    pub flank_backstab_prob: f32,
    pub runby_target_node: Option<usize>,
    pub runby_target_prob: f32,
    pub rally_hub_node: Option<usize>,
    pub defend_anchor_node: Option<usize>,
    pub defend_anchor_prob: f32,
    pub spot_target_node: Option<usize>,
    pub spot_target_prob: f32,
    pub active_recon_node: Option<usize>,
    pub active_recon_prob: f32,
    pub next_expand_node: Option<usize>,
    pub next_expand_prob: f32,
    pub reinforce_mode: u8,
}

#[derive(Default)]
pub struct OpsPointerController {
    model: Option<Arc<OpsPointerBundle>>,
    weights_sha256: Option<String>,
    last_eval_tick: Option<u32>,
    active_matchup: Option<usize>,
    current: OpsPointerAdvice,
}

fn best_node_with_prob(
    probs: &[f32; MAX_MAP_NODES],
    mask: &[f32; MAX_MAP_NODES],
    min_prob: f32,
) -> (Option<usize>, f32) {
    probs
        .iter()
        .enumerate()
        .filter(|&(i, &p)| mask[i] > 0.5 && p >= min_prob)
        .max_by(|(ia, a), (ib, b)| a.total_cmp(b).then(ib.cmp(ia)))
        .map_or((None, 0.0), |(i, &p)| (Some(i), p))
}

impl OpsPointerController {
    /// Load weights from `MOTHMAN_OPS_POINTER_WEIGHTS` env var, else embedded JSON.
    pub fn load_default() -> Result<Self, String> {
        if let Ok(path_str) = env::var("MOTHMAN_OPS_POINTER_WEIGHTS")
            && !path_str.trim().is_empty()
        {
            let (bundle, sha) = OpsPointerBundle::from_file(Path::new(path_str.trim()))?;
            return Ok(Self {
                model: Some(Arc::new(bundle)),
                weights_sha256: Some(sha),
                ..Self::default()
            });
        }
        let embedded: &str =
            include_str!(concat!(env!("OUT_DIR"), "/embedded_ops_pointer_v1.json"));
        if embedded.trim().is_empty() {
            return Ok(Self::default());
        }
        let bundle = OpsPointerBundle::from_json_str(embedded)?;
        let sha = crate::local::macro_meta::sha256_hex_pub(embedded.as_bytes());
        Ok(Self {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some(sha),
            ..Self::default()
        })
    }

    pub fn has_model(&self) -> bool {
        self.model.is_some()
    }

    pub fn schema(&self) -> Option<u32> {
        self.model.as_ref().map(|m| m.schema)
    }

    pub fn active_matchup(&self) -> Option<usize> {
        self.active_matchup
    }

    /// Matchup-calibrated pointer confidence threshold for `task_idx`, strictly gated on
    /// `schema >= 6` with a resolved matchup (`active_matchup == Some(mu)`). Returns `fallback`
    /// unchanged for `schema <= 5` or unrevealed Random opponents (#797).
    pub fn pointer_threshold_or(&self, task_idx: usize, fallback: f32) -> f32 {
        let Some(model) = &self.model else {
            return fallback;
        };
        if model.schema < OPS_POINTER_SCHEMA_V6 {
            return fallback;
        }
        let Some(mu) = self.active_matchup else {
            return fallback;
        };
        model
            .calibration
            .matchup_pointer_calibrated_thresholds
            .as_ref()
            .and_then(|mat| mat.get(mu))
            .and_then(|row| row.get(task_idx).copied())
            .unwrap_or(fallback)
    }

    /// Matchup-specific reinforce mode base rates `[stream, batch_hold, divert_home]` when
    /// `schema >= 6` and the matchup is resolved, else `None`.
    pub fn reinforce_base_rates(&self) -> Option<&[f32]> {
        let model = self.model.as_ref()?;
        if model.schema < OPS_POINTER_SCHEMA_V6 {
            return None;
        }
        let mu = self.active_matchup?;
        model
            .calibration
            .matchup_reinforce_base_rates
            .as_ref()
            .and_then(|mat| mat.get(mu))
            .map(Vec::as_slice)
    }

    /// Early activation tick matching the loaded bundle's training horizon (`1:00` for v3,
    /// `2:00` for v2/v1).
    pub fn early_min_tick(&self) -> u32 {
        if self.schema().is_some_and(|s| s >= OPS_POINTER_SCHEMA_V3) {
            OPS_POINTER_EARLY_MIN_TICK_V3
        } else {
            OPS_POINTER_EARLY_MIN_TICK
        }
    }

    pub fn weights_sha256(&self) -> Option<&str> {
        self.weights_sha256.as_deref()
    }

    pub fn current(&self) -> OpsPointerAdvice {
        self.current
    }

    /// Evaluate the 2.5s spatial pointer model (`v1` 26/12). Strict no-op before `OPS_POINTER_MIN_TICK` (5:00).
    pub fn observe(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let Some(model) = &self.model else {
            return OpsPointerAdvice::default();
        };
        if tick < OPS_POINTER_MIN_TICK {
            return OpsPointerAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward(node_feats, global_feats, node_mask);
        self.apply_output(tick, home_threat, &out, node_mask)
    }

    /// Evaluate the 2.5s spatial pointer model (`v2` 27/14/8; also supports `v1` bundles).
    /// Strict no-op before `OPS_POINTER_MIN_TICK` (5:00).
    pub fn observe_v2(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V2],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.observe_v2_from(
            tick,
            OPS_POINTER_MIN_TICK,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
        )
    }

    /// Evaluate `OpsPointer v2` from `2:00` (`OPS_POINTER_EARLY_MIN_TICK`) onward once the
    /// opponent's race is resolved (matching `ops_pointer_v2.npz` training coverage).
    pub fn observe_v2_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V2],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.observe_v2_from(
            tick,
            OPS_POINTER_EARLY_MIN_TICK,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
        )
    }

    /// Evaluate `OpsPointer v3` (`28d`/`22d`, backward-compatible with `v1`/`v2` bundles).
    /// Strict no-op before `OPS_POINTER_MIN_TICK` (5:00).
    pub fn observe_v3(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V3]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.observe_v3_from(
            tick,
            OPS_POINTER_MIN_TICK,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
        )
    }

    /// Evaluate `OpsPointer v3` from `early_min_tick()` (`1:00` for v3, `2:00` for v2) onward.
    pub fn observe_v3_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V3]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let min_tick = self.early_min_tick();
        self.observe_v3_from(
            tick,
            min_tick,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
        )
    }

    fn observe_v3_from(
        &mut self,
        tick: u32,
        min_tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V3]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let Some(model) = &self.model else {
            return OpsPointerAdvice::default();
        };
        if tick < min_tick {
            return OpsPointerAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward_v3(node_feats, global_feats, node_mask);
        self.apply_output(tick, home_threat, &out, node_mask)
    }

    /// Evaluate `OpsPointer v4` (`32d`/`22d` + `6d` pairwise edges; backward-compatible with `v1..v3`).
    /// Strict no-op before `OPS_POINTER_MIN_TICK` (5:00).
    pub fn observe_v4(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V4]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.observe_v4_from(
            tick,
            OPS_POINTER_MIN_TICK,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    /// Evaluate `OpsPointer v4` from `early_min_tick()` (`1:00` for v3/v4, `2:00` for v2) onward.
    pub fn observe_v4_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V4]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let min_tick = self.early_min_tick();
        self.observe_v4_from(
            tick,
            min_tick,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn observe_v4_from(
        &mut self,
        tick: u32,
        min_tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V4]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let Some(model) = &self.model else {
            return OpsPointerAdvice::default();
        };
        if tick < min_tick {
            return OpsPointerAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward_v4(node_feats, global_feats, node_mask, edge_feats);
        self.apply_output(tick, home_threat, &out, node_mask)
    }

    /// Evaluate `OpsPointer v5` (`38d`/`22d` + `6d` pairwise edges; backward-compatible with `v1..v4`).
    /// Strict no-op before `OPS_POINTER_MIN_TICK` (5:00).
    pub fn observe_v5(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.observe_v5_from(
            tick,
            OPS_POINTER_MIN_TICK,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    /// Evaluate `OpsPointer v5` from `early_min_tick()` (`1:00` for v3/v4/v5, `2:00` for v2) onward.
    pub fn observe_v5_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let min_tick = self.early_min_tick();
        self.observe_v5_from(
            tick,
            min_tick,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn observe_v5_from(
        &mut self,
        tick: u32,
        min_tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V3],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let Some(model) = &self.model else {
            return OpsPointerAdvice::default();
        };
        if tick < min_tick {
            return OpsPointerAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward_v5(node_feats, global_feats, node_mask, edge_feats);
        self.active_matchup = None;
        self.apply_output(tick, home_threat, &out, node_mask)
    }

    /// Evaluate `OpsPointer v6` (`38d`/`31d` + `6d` pairwise edges + 9-way matchup calibration;
    /// backward-compatible with `v1..v5`). Strict no-op before `OPS_POINTER_MIN_TICK` (5:00).
    pub fn observe_v6(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V6],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.observe_v6_from(
            tick,
            OPS_POINTER_MIN_TICK,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    /// Evaluate `OpsPointer v6` from `early_min_tick()` (`1:00` for v3..v6, `2:00` for v2) onward.
    pub fn observe_v6_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V6],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let min_tick = self.early_min_tick();
        self.observe_v6_from(
            tick,
            min_tick,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn observe_v6_from(
        &mut self,
        tick: u32,
        min_tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V6],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let Some(model) = &self.model else {
            return OpsPointerAdvice::default();
        };
        if tick < min_tick {
            return OpsPointerAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward_v6(node_feats, global_feats, node_mask, edge_feats);
        self.active_matchup = if model.schema >= OPS_POINTER_SCHEMA_V6 {
            matchup_index_from_onehot(&global_feats[GF_MATCHUP_TVT..OPS_GLOBAL_FEAT_DIM_V6])
        } else {
            None
        };
        self.apply_output(tick, home_threat, &out, node_mask)
    }

    /// Evaluate `OpsPointer v7` (`45d`/`39d` + `6d` pairwise edges + 9-way matchup calibration;
    /// backward-compatible with `v1..v6`). Strict no-op before `OPS_POINTER_MIN_TICK` (5:00).
    pub fn observe_v7(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V7],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.observe_v7_from(
            tick,
            OPS_POINTER_MIN_TICK,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    /// Evaluate `OpsPointer v7` from `early_min_tick()` (`1:00` for v3..v7, `2:00` for v2) onward.
    pub fn observe_v7_early(
        &mut self,
        tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V7],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let min_tick = self.early_min_tick();
        self.observe_v7_from(
            tick,
            min_tick,
            home_threat,
            node_feats,
            global_feats,
            node_mask,
            edge_feats,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn observe_v7_from(
        &mut self,
        tick: u32,
        min_tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V7],
        node_mask: &[f32; MAX_MAP_NODES],
        edge_feats: &[[[f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let Some(model) = &self.model else {
            return OpsPointerAdvice::default();
        };
        if tick < min_tick {
            return OpsPointerAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward_v7(node_feats, global_feats, node_mask, edge_feats);
        self.active_matchup = if model.schema >= OPS_POINTER_SCHEMA_V6 {
            matchup_index_from_onehot(&global_feats[GF_MATCHUP_TVT..OPS_GLOBAL_FEAT_DIM_V6])
        } else {
            None
        };
        self.apply_output(tick, home_threat, &out, node_mask)
    }

    fn observe_v2_from(
        &mut self,
        tick: u32,
        min_tick: u32,
        home_threat: bool,
        node_feats: &[[f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES],
        global_feats: &[f32; OPS_GLOBAL_FEAT_DIM_V2],
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        let Some(model) = &self.model else {
            return OpsPointerAdvice::default();
        };
        if tick < min_tick {
            return OpsPointerAdvice::default();
        }
        let step = model.step_loops.max(1);
        let due = self
            .last_eval_tick
            .is_none_or(|prev| tick.saturating_sub(prev) >= step);
        if !due && !home_threat {
            return self.current;
        }
        let out = model.forward_v2(node_feats, global_feats, node_mask);
        self.apply_output(tick, home_threat, &out, node_mask)
    }

    fn apply_output(
        &mut self,
        tick: u32,
        home_threat: bool,
        out: &OpsPointerOutput,
        node_mask: &[f32; MAX_MAP_NODES],
    ) -> OpsPointerAdvice {
        self.last_eval_tick = Some(tick);

        let reinforce_mode = if home_threat {
            REINFORCE_DIVERT_HOME
        } else {
            out.reinforce_probs
                .iter()
                .enumerate()
                .max_by(|(ia, a), (ib, b)| a.total_cmp(b).then(ib.cmp(ia)))
                .map_or(REINFORCE_STREAM, |(idx, _)| idx as u8)
        };

        let (main_push_node, main_push_prob) =
            best_node_with_prob(&out.node_probs[TASK_MAIN_PUSH], node_mask, 0.15);
        let (flank_backstab_node, flank_backstab_prob) =
            best_node_with_prob(&out.node_probs[TASK_FLANK_BACKSTAB], node_mask, 0.15);
        let (runby_target_node, runby_target_prob) =
            best_node_with_prob(&out.node_probs[TASK_RUNBY_TARGET], node_mask, 0.15);
        let (rally_hub_node, _) =
            best_node_with_prob(&out.node_probs[TASK_RALLY_HUB], node_mask, 0.15);
        let (defend_anchor_node, defend_anchor_prob) =
            best_node_with_prob(&out.node_probs[TASK_DEFEND_ANCHOR], node_mask, 0.15);
        let (spot_target_node, spot_target_prob) =
            best_node_with_prob(&out.node_probs[TASK_SPOT_TARGET], node_mask, 0.15);
        let (active_recon_node, active_recon_prob) = out
            .node_probs
            .get(TASK_ACTIVE_RECON_TARGET)
            .map_or((None, 0.0), |p| best_node_with_prob(p, node_mask, 0.12));
        let (next_expand_node, next_expand_prob) = out
            .node_probs
            .get(TASK_NEXT_EXPAND_OR_ANCHOR)
            .map_or((None, 0.0), |p| best_node_with_prob(p, node_mask, 0.15));

        self.current = OpsPointerAdvice {
            active: true,
            main_push_node,
            main_push_prob,
            flank_backstab_node,
            flank_backstab_prob,
            runby_target_node,
            runby_target_prob,
            rally_hub_node,
            defend_anchor_node,
            defend_anchor_prob,
            spot_target_node,
            spot_target_prob,
            active_recon_node,
            active_recon_prob,
            next_expand_node,
            next_expand_prob,
            reinforce_mode,
        };
        self.current
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::local::macro_meta::MATCHUP_NAMES;

    fn synthetic_ops_bundle() -> OpsPointerBundle {
        let d = 8;
        let nh = 2;
        let ff = 8;
        let rh = 6;
        let nf_dim = OPS_NODE_FEAT_DIM;
        let lin = |out: usize, inp: usize, val: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: (0..out).map(|i| i as f32 * 0.01).collect(),
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        OpsPointerBundle {
            schema: OPS_POINTER_SCHEMA,
            name: OPS_POINTER_NAME.into(),
            step_loops: OPS_POINTER_STEP_LOOPS,
            max_nodes: MAX_MAP_NODES,
            node_feat_dim: nf_dim,
            global_feat_dim: OPS_GLOBAL_FEAT_DIM,
            edge_feat_dim: 0,
            node_feature_names: vec![],
            global_feature_names: vec![],
            edge_feature_names: vec![],
            task_names: vec![],
            reinforce_names: vec![],
            matchup_names: vec![],
            dims: OpsPointerDims {
                d,
                n_heads: nh,
                ff_dim: ff,
                loop_steps: 3,
                reinforce_h: rh,
                edge_h: 0,
            },
            norm: OpsPointerNorm {
                node_mean: vec![0.0; nf_dim],
                node_inv_std: vec![1.0; nf_dim],
                global_mean: vec![0.0; OPS_GLOBAL_FEAT_DIM],
                global_inv_std: vec![1.0; OPS_GLOBAL_FEAT_DIM],
            },
            weights: OpsPointerWeights {
                node_fc: lin(d, nf_dim + OPS_GLOBAL_FEAT_DIM, 0.02),
                node_ln: ln(d),
                attn_ln: ln(d),
                attn_qkv: lin(3 * d, d, 0.03),
                attn_proj: lin(d, d, 0.02),
                ffn_ln: ln(d),
                ffn_fc1: lin(ff, d, 0.02),
                ffn_fc2: lin(d, ff, 0.02),
                step_emb: None,
                edge_fc1: None,
                edge_fc2: None,
                pointer_head: lin(NUM_OPS_TASKS, 2 * d, 0.04),
                reinforce_fc: lin(rh, 2 * d + OPS_GLOBAL_FEAT_DIM, 0.02),
                reinforce_ln: ln(rh),
                reinforce_head: lin(NUM_REINFORCE_MODES, rh, 0.05),
            },
            calibration: OpsPointerCalibration {
                pointer_temps: vec![1.0; NUM_OPS_TASKS],
                reinforce_temp: 1.0,
                ..Default::default()
            },
        }
    }

    #[test]
    fn ops_pointer_masked_nodes_stay_zero_and_opening_guard_holds() {
        let bundle = synthetic_ops_bundle();
        bundle.validate().expect("valid ops pointer bundle");
        let nf = [[0.2_f32; OPS_NODE_FEAT_DIM]; MAX_MAP_NODES];
        let gf = [0.1_f32; OPS_GLOBAL_FEAT_DIM];
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        for v in &mut mask[0..6] {
            *v = 1.0;
        }
        let out = bundle.forward(&nf, &gf, &mask);
        for row in out.node_probs.iter().take(NUM_OPS_TASKS) {
            let sum: f32 = row.iter().sum();
            assert!((sum - 1.0).abs() < 1e-4);
            for (i, &prob) in row.iter().enumerate().take(MAX_MAP_NODES).skip(6) {
                assert_eq!(prob, 0.0, "masked node {i} must have prob 0");
            }
        }
        let mut ctrl = OpsPointerController {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some("test".into()),
            ..Default::default()
        };
        assert!(!ctrl.observe(6716, false, &nf, &gf, &mask).active);
        assert!(ctrl.observe(6720, false, &nf, &gf, &mask).active);
    }

    #[test]
    fn ops_pointer_v3_validates_28d_22d_and_activates_from_1m_early_horizon() {
        let d = 8;
        let nh = 2;
        let ff = 8;
        let rh = 6;
        let lin = |out: usize, inp: usize, val: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: (0..out).map(|i| i as f32 * 0.01).collect(),
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let bundle = OpsPointerBundle {
            schema: OPS_POINTER_SCHEMA_V3,
            name: OPS_POINTER_NAME_V3.into(),
            step_loops: OPS_POINTER_STEP_LOOPS,
            max_nodes: MAX_MAP_NODES,
            node_feat_dim: OPS_NODE_FEAT_DIM_V3,
            global_feat_dim: OPS_GLOBAL_FEAT_DIM_V3,
            edge_feat_dim: 0,
            node_feature_names: crate::local::map_graph::NODE_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            global_feature_names: crate::local::map_graph::GLOBAL_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            edge_feature_names: vec![],
            task_names: vec![],
            reinforce_names: vec![],
            matchup_names: vec![],
            dims: OpsPointerDims {
                d,
                n_heads: nh,
                ff_dim: ff,
                loop_steps: 3,
                reinforce_h: rh,
                edge_h: 0,
            },
            norm: OpsPointerNorm {
                node_mean: vec![0.0; OPS_NODE_FEAT_DIM_V3],
                node_inv_std: vec![1.0; OPS_NODE_FEAT_DIM_V3],
                global_mean: vec![0.0; OPS_GLOBAL_FEAT_DIM_V3],
                global_inv_std: vec![1.0; OPS_GLOBAL_FEAT_DIM_V3],
            },
            weights: OpsPointerWeights {
                node_fc: lin(d, OPS_NODE_FEAT_DIM_V3 + OPS_GLOBAL_FEAT_DIM_V3, 0.02),
                node_ln: ln(d),
                attn_ln: ln(d),
                attn_qkv: lin(3 * d, d, 0.03),
                attn_proj: lin(d, d, 0.02),
                ffn_ln: ln(d),
                ffn_fc1: lin(ff, d, 0.02),
                ffn_fc2: lin(d, ff, 0.02),
                step_emb: Some(vec![vec![0.01; d]; 3]),
                edge_fc1: None,
                edge_fc2: None,
                pointer_head: lin(NUM_OPS_TASKS_V2, 2 * d, 0.04),
                reinforce_fc: lin(rh, 2 * d + OPS_GLOBAL_FEAT_DIM_V3, 0.02),
                reinforce_ln: ln(rh),
                reinforce_head: lin(NUM_REINFORCE_MODES, rh, 0.05),
            },
            calibration: OpsPointerCalibration {
                pointer_temps: vec![1.0; NUM_OPS_TASKS_V2],
                reinforce_temp: 1.0,
                ..Default::default()
            },
        };
        bundle.validate().expect("valid v3 ops pointer bundle");
        let nf = [[0.15_f32; OPS_NODE_FEAT_DIM_V3]; MAX_MAP_NODES];
        let gf = [0.2_f32; OPS_GLOBAL_FEAT_DIM_V3];
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        for v in &mut mask[0..8] {
            *v = 1.0;
        }
        let out = bundle.forward_v3(&nf, &gf, &mask);
        assert_eq!(out.node_probs.len(), NUM_OPS_TASKS_V2);
        for row in &out.node_probs {
            let sum: f32 = row.iter().sum();
            assert!((sum - 1.0).abs() < 1e-4);
            for &prob in &row[8..] {
                assert_eq!(prob, 0.0);
            }
        }
        let mut ctrl = OpsPointerController {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some("v3test".into()),
            ..Default::default()
        };
        assert_eq!(ctrl.early_min_tick(), OPS_POINTER_EARLY_MIN_TICK_V3);
        assert!(!ctrl.observe_v3_early(1340, false, &nf, &gf, &mask).active);
        assert!(ctrl.observe_v3_early(1344, false, &nf, &gf, &mask).active);
        assert!(!ctrl.observe_v3(6716, false, &nf, &gf, &mask).active);
        assert!(ctrl.observe_v3(6720, false, &nf, &gf, &mask).active);
    }

    #[test]
    fn w21_ops_pointer_v4_validates_32d_22d_6d_edges_and_phase_calibration() {
        let d = 8;
        let nh = 2;
        let ff = 8;
        let rh = 6;
        let eh = 4;
        let lin = |out: usize, inp: usize, val: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: (0..out).map(|i| i as f32 * 0.02).collect(),
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let bundle = OpsPointerBundle {
            schema: OPS_POINTER_SCHEMA_V4,
            name: OPS_POINTER_NAME_V4.into(),
            step_loops: OPS_POINTER_STEP_LOOPS,
            max_nodes: MAX_MAP_NODES,
            node_feat_dim: OPS_NODE_FEAT_DIM_V4,
            global_feat_dim: OPS_GLOBAL_FEAT_DIM_V3,
            edge_feat_dim: OPS_EDGE_FEAT_DIM_V4,
            node_feature_names: crate::local::map_graph::NODE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            global_feature_names: crate::local::map_graph::GLOBAL_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            edge_feature_names: crate::local::map_graph::EDGE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            task_names: vec![],
            reinforce_names: vec![],
            matchup_names: vec![],
            dims: OpsPointerDims {
                d,
                n_heads: nh,
                ff_dim: ff,
                loop_steps: 3,
                reinforce_h: rh,
                edge_h: eh,
            },
            norm: OpsPointerNorm {
                node_mean: vec![0.0; OPS_NODE_FEAT_DIM_V4],
                node_inv_std: vec![1.0; OPS_NODE_FEAT_DIM_V4],
                global_mean: vec![0.0; OPS_GLOBAL_FEAT_DIM_V3],
                global_inv_std: vec![1.0; OPS_GLOBAL_FEAT_DIM_V3],
            },
            weights: OpsPointerWeights {
                node_fc: lin(d, OPS_NODE_FEAT_DIM_V4 + OPS_GLOBAL_FEAT_DIM_V3, 0.02),
                node_ln: ln(d),
                attn_ln: ln(d),
                attn_qkv: lin(3 * d, d, 0.03),
                attn_proj: lin(d, d, 0.02),
                ffn_ln: ln(d),
                ffn_fc1: lin(ff, d, 0.02),
                ffn_fc2: lin(d, ff, 0.02),
                step_emb: Some(vec![vec![0.01; d]; 3]),
                edge_fc1: Some(lin(eh, OPS_EDGE_FEAT_DIM_V4, 0.15)),
                edge_fc2: Some(lin(nh, eh, 0.20)),
                pointer_head: lin(NUM_OPS_TASKS_V2, 2 * d, 0.04),
                reinforce_fc: lin(rh, 2 * d + OPS_GLOBAL_FEAT_DIM_V3, 0.02),
                reinforce_ln: ln(rh),
                reinforce_head: lin(NUM_REINFORCE_MODES, rh, 0.05),
            },
            calibration: OpsPointerCalibration {
                pointer_temps: vec![1.0; NUM_OPS_TASKS_V2],
                reinforce_temp: 1.0,
                phase_pointer_temps: Some(vec![
                    vec![0.5; NUM_OPS_TASKS_V2],
                    vec![1.0; NUM_OPS_TASKS_V2],
                    vec![2.0; NUM_OPS_TASKS_V2],
                    vec![2.5; NUM_OPS_TASKS_V2],
                ]),
                phase_reinforce_temps: Some(vec![0.5, 1.0, 2.0, 2.5]),
                ..OpsPointerCalibration::default()
            },
        };
        bundle.validate().expect("valid v4 ops pointer bundle");
        let mut nf = [[0.15_f32; OPS_NODE_FEAT_DIM_V4]; MAX_MAP_NODES];
        nf[0][0] = 1.0;
        nf[1][1] = 1.0;
        let mut gf = [0.2_f32; OPS_GLOBAL_FEAT_DIM_V3];
        gf[6] = (1.0_f32 + 15000.0 / 1344.0).ln() / 3.0;
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        for v in &mut mask[0..6] {
            *v = 1.0;
        }
        let mut ef = [[[0.0_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];
        ef[0][1][0] = 0.35;
        ef[0][1][5] = 0.80;
        let out = bundle.forward_v4(&nf, &gf, &mask, &ef);
        assert_eq!(out.node_probs.len(), NUM_OPS_TASKS_V2);
        for row in &out.node_probs {
            let sum: f32 = row.iter().sum();
            assert!((sum - 1.0).abs() < 1e-4);
            for &prob in &row[6..] {
                assert_eq!(prob, 0.0);
            }
        }
        let mut ctrl = OpsPointerController {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some("v4test".into()),
            ..Default::default()
        };
        assert_eq!(ctrl.schema(), Some(OPS_POINTER_SCHEMA_V4));
        assert_eq!(ctrl.early_min_tick(), OPS_POINTER_EARLY_MIN_TICK_V3);
        assert!(
            !ctrl
                .observe_v4_early(1340, false, &nf, &gf, &mask, &ef)
                .active
        );
        assert!(
            ctrl.observe_v4_early(1344, false, &nf, &gf, &mask, &ef)
                .active
        );
    }

    #[test]
    fn ops_pointer_load_default_validates_embedded_weights_when_configured() {
        let ctrl = OpsPointerController::load_default().expect("load_default must validate");
        if let Some(sha) = ctrl.weights_sha256() {
            assert_eq!(sha.len(), 64);
            assert!(ctrl.has_model());
        }
    }

    #[derive(Deserialize)]
    struct GoldenFile {
        model_sha256: String,
        cases: Vec<GoldenCase>,
    }

    #[derive(Deserialize)]
    struct GoldenExpected {
        node_logits: Vec<Vec<f32>>,
        node_probs: Vec<Vec<f32>>,
        reinforce_logits: Vec<f32>,
        reinforce_probs: Vec<f32>,
    }

    #[derive(Deserialize)]
    struct GoldenCase {
        node_feats: Vec<Vec<f32>>,
        global_feats: Vec<f32>,
        node_mask: Vec<f32>,
        #[serde(default)]
        edge_feats: Option<Vec<Vec<Vec<f32>>>>,
        expected: GoldenExpected,
    }

    #[test]
    #[ignore = "requires MOTHMAN_OPS_POINTER_GOLDEN_DIR pointing to ops_pointer_v1|v2|v3|v4.json + golden_vectors.json"]
    fn ops_pointer_v1_golden_vectors_match_python_when_exported() {
        let dir =
            env::var("MOTHMAN_OPS_POINTER_GOLDEN_DIR").expect("set MOTHMAN_OPS_POINTER_GOLDEN_DIR");
        let base = Path::new(&dir);
        let model_path = if base.join("ops_pointer_v6.json").exists() {
            base.join("ops_pointer_v6.json")
        } else if base.join("ops_pointer_v5.json").exists() {
            base.join("ops_pointer_v5.json")
        } else if base.join("ops_pointer_v4.json").exists() {
            base.join("ops_pointer_v4.json")
        } else if base.join("ops_pointer_v3.json").exists() {
            base.join("ops_pointer_v3.json")
        } else if base.join("ops_pointer_v2.json").exists() {
            base.join("ops_pointer_v2.json")
        } else {
            base.join("ops_pointer_v1.json")
        };
        let (bundle, sha) =
            OpsPointerBundle::from_file(&model_path).expect("load ops_pointer json");
        if bundle.schema == OPS_POINTER_SCHEMA_V6 {
            let expected_nf: Vec<String> = crate::local::map_graph::NODE_FEATURE_NAMES_V5
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_gf: Vec<String> = crate::local::map_graph::GLOBAL_FEATURE_NAMES_V6
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_ef: Vec<String> = crate::local::map_graph::EDGE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_mu: Vec<String> = MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect();
            assert_eq!(bundle.node_feature_names, expected_nf);
            assert_eq!(bundle.global_feature_names, expected_gf);
            assert_eq!(bundle.edge_feature_names, expected_ef);
            assert_eq!(bundle.matchup_names, expected_mu);
        } else if bundle.schema == OPS_POINTER_SCHEMA_V5 {
            let expected_nf: Vec<String> = crate::local::map_graph::NODE_FEATURE_NAMES_V5
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_gf: Vec<String> = crate::local::map_graph::GLOBAL_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_ef: Vec<String> = crate::local::map_graph::EDGE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.node_feature_names, expected_nf,
                "Rust map_graph NODE_FEATURE_NAMES_V5 must match ops_pointer_v5.json slot-for-slot"
            );
            assert_eq!(
                bundle.global_feature_names, expected_gf,
                "Rust map_graph GLOBAL_FEATURE_NAMES_V3 must match ops_pointer_v5.json slot-for-slot"
            );
            assert_eq!(
                bundle.edge_feature_names, expected_ef,
                "Rust map_graph EDGE_FEATURE_NAMES_V4 must match ops_pointer_v5.json slot-for-slot"
            );
        } else if bundle.schema == OPS_POINTER_SCHEMA_V4 {
            let expected_nf: Vec<String> = crate::local::map_graph::NODE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_gf: Vec<String> = crate::local::map_graph::GLOBAL_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_ef: Vec<String> = crate::local::map_graph::EDGE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.node_feature_names, expected_nf,
                "Rust map_graph NODE_FEATURE_NAMES_V4 must match ops_pointer_v4.json slot-for-slot"
            );
            assert_eq!(
                bundle.global_feature_names, expected_gf,
                "Rust map_graph GLOBAL_FEATURE_NAMES_V3 must match ops_pointer_v4.json slot-for-slot"
            );
            assert_eq!(
                bundle.edge_feature_names, expected_ef,
                "Rust map_graph EDGE_FEATURE_NAMES_V4 must match ops_pointer_v4.json slot-for-slot"
            );
        } else if bundle.schema == OPS_POINTER_SCHEMA_V3 {
            let expected_nf: Vec<String> = crate::local::map_graph::NODE_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            let expected_gf: Vec<String> = crate::local::map_graph::GLOBAL_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect();
            assert_eq!(
                bundle.node_feature_names, expected_nf,
                "Rust map_graph NODE_FEATURE_NAMES_V3 must match ops_pointer_v3.json slot-for-slot"
            );
            assert_eq!(
                bundle.global_feature_names, expected_gf,
                "Rust map_graph GLOBAL_FEATURE_NAMES_V3 must match ops_pointer_v3.json slot-for-slot"
            );
        }
        let gtxt =
            fs::read_to_string(base.join("golden_vectors.json")).expect("read golden_vectors.json");
        let golden: GoldenFile = serde_json::from_str(&gtxt).expect("parse golden_vectors.json");
        assert_eq!(sha, golden.model_sha256, "model SHA mismatch");
        assert!(!golden.cases.is_empty());

        let n_tasks = bundle.num_tasks();
        let mut max_diff = 0.0_f32;
        for (ci, case) in golden.cases.iter().enumerate() {
            let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES];
            for (i, row) in case.node_feats.iter().enumerate().take(MAX_MAP_NODES) {
                for (k, &v) in row.iter().enumerate().take(OPS_NODE_FEAT_DIM_V5) {
                    nf[i][k] = v;
                }
            }
            let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V6];
            for (k, &v) in case
                .global_feats
                .iter()
                .enumerate()
                .take(OPS_GLOBAL_FEAT_DIM_V6)
            {
                gf[k] = v;
            }
            let mut mask = [0.0_f32; MAX_MAP_NODES];
            for (i, &v) in case.node_mask.iter().enumerate().take(MAX_MAP_NODES) {
                mask[i] = v;
            }
            let mut ef = [[[0.0_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];
            if let Some(raw_ef) = &case.edge_feats {
                for (i, mat) in raw_ef.iter().enumerate().take(MAX_MAP_NODES) {
                    for (j, vec) in mat.iter().enumerate().take(MAX_MAP_NODES) {
                        for (k, &v) in vec.iter().enumerate().take(OPS_EDGE_FEAT_DIM_V4) {
                            ef[i][j][k] = v;
                        }
                    }
                }
            }
            let out = bundle.forward_v6(&nf, &gf, &mask, &ef);
            assert_eq!(out.node_logits.len(), n_tasks);
            for t in 0..n_tasks {
                for (i, &m) in mask.iter().enumerate() {
                    if m > 0.5 {
                        max_diff = max_diff
                            .max((out.node_logits[t][i] - case.expected.node_logits[t][i]).abs());
                    }
                    max_diff =
                        max_diff.max((out.node_probs[t][i] - case.expected.node_probs[t][i]).abs());
                }
            }
            for k in 0..NUM_REINFORCE_MODES {
                max_diff = max_diff
                    .max((out.reinforce_logits[k] - case.expected.reinforce_logits[k]).abs());
                max_diff =
                    max_diff.max((out.reinforce_probs[k] - case.expected.reinforce_probs[k]).abs());
            }
            assert!(
                max_diff < 1e-4,
                "ops_pointer golden parity failed on case {ci}: max_diff={max_diff:.6e}"
            );
        }
        println!(
            "ops_pointer_v{} golden parity: {} cases ({} tasks), max_abs_diff = {:.3e}",
            bundle.schema,
            golden.cases.len(),
            n_tasks,
            max_diff
        );
    }

    #[test]
    fn ops_pointer_v5_schema_validate_forward_and_observe() {
        let d = 16usize;
        let nh = 4usize;
        let ff = 16usize;
        let rh = 8usize;
        let eh = 8usize;
        let lin = |out: usize, inp: usize, val: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: vec![0.0; out],
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let bundle = OpsPointerBundle {
            schema: OPS_POINTER_SCHEMA_V5,
            name: OPS_POINTER_NAME_V5.to_owned(),
            step_loops: OPS_POINTER_STEP_LOOPS,
            max_nodes: MAX_MAP_NODES,
            node_feat_dim: OPS_NODE_FEAT_DIM_V5,
            global_feat_dim: OPS_GLOBAL_FEAT_DIM_V3,
            edge_feat_dim: OPS_EDGE_FEAT_DIM_V4,
            node_feature_names: crate::local::map_graph::NODE_FEATURE_NAMES_V5
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            global_feature_names: crate::local::map_graph::GLOBAL_FEATURE_NAMES_V3
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            edge_feature_names: crate::local::map_graph::EDGE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            task_names: vec![
                "main_push".into(),
                "flank_backstab".into(),
                "runby_target".into(),
                "rally_hub".into(),
                "defend_anchor".into(),
                "spot_target".into(),
                "active_recon_target".into(),
                "next_expand_or_anchor_target".into(),
            ],
            reinforce_names: vec!["stream".into(), "batch_hold".into(), "divert_home".into()],
            matchup_names: vec![],
            dims: OpsPointerDims {
                d,
                n_heads: nh,
                ff_dim: ff,
                loop_steps: 3,
                reinforce_h: rh,
                edge_h: eh,
            },
            norm: OpsPointerNorm {
                node_mean: vec![0.0; OPS_NODE_FEAT_DIM_V5],
                node_inv_std: vec![1.0; OPS_NODE_FEAT_DIM_V5],
                global_mean: vec![0.0; OPS_GLOBAL_FEAT_DIM_V3],
                global_inv_std: vec![1.0; OPS_GLOBAL_FEAT_DIM_V3],
            },
            weights: OpsPointerWeights {
                node_fc: lin(d, OPS_NODE_FEAT_DIM_V5 + OPS_GLOBAL_FEAT_DIM_V3, 0.02),
                node_ln: ln(d),
                attn_ln: ln(d),
                attn_qkv: lin(3 * d, d, 0.01),
                attn_proj: lin(d, d, 0.01),
                ffn_ln: ln(d),
                ffn_fc1: lin(ff, d, 0.01),
                ffn_fc2: lin(d, ff, 0.01),
                pointer_head: lin(NUM_OPS_TASKS_V2, 2 * d, 0.02),
                reinforce_fc: lin(rh, 2 * d + OPS_GLOBAL_FEAT_DIM_V3, 0.02),
                reinforce_ln: ln(rh),
                reinforce_head: lin(NUM_REINFORCE_MODES, rh, 0.02),
                step_emb: Some(vec![vec![0.01; d]; 3]),
                edge_fc1: Some(lin(eh, OPS_EDGE_FEAT_DIM_V4, 0.05)),
                edge_fc2: Some(lin(nh, eh, 0.05)),
            },
            calibration: OpsPointerCalibration {
                pointer_temps: vec![1.0; NUM_OPS_TASKS_V2],
                reinforce_temp: 1.0,
                phase_pointer_temps: Some(vec![vec![1.0; NUM_OPS_TASKS_V2]; NUM_PHASE_BUCKETS]),
                phase_reinforce_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                ..OpsPointerCalibration::default()
            },
        };
        bundle.validate().expect("v5 ops_pointer bundle valid");

        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES];
        nf[0][crate::local::map_graph::NF_ENEMY_CREEP_COVERAGE_FRAC] = 0.75;
        nf[0][crate::local::map_graph::NF_NODE_ELEVATION_REL_NORM] = 0.50;
        nf[0][crate::local::map_graph::NF_NODE_CHOKE_OPENNESS] = 0.43;
        nf[0][crate::local::map_graph::NF_NODE_HAS_RAMP_ACCESS_FLAG] = 1.0;
        nf[0][crate::local::map_graph::NF_SEEN_ENEMY_SIEGE_VAL_NEAR] = 0.85;
        nf[0][crate::local::map_graph::NF_OWN_SIEGE_VAL_NEAR] = 0.35;
        let gf = [0.1_f32; OPS_GLOBAL_FEAT_DIM_V3];
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        mask[0] = 1.0;
        mask[1] = 1.0;
        let ef = [[[0.1_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];

        let out = bundle.forward_v5(&nf, &gf, &mask, &ef);
        assert_eq!(out.node_probs.len(), NUM_OPS_TASKS_V2);
        for (t, probs) in out.node_probs.iter().enumerate().take(NUM_OPS_TASKS_V2) {
            let sum_p: f32 = probs.iter().sum();
            assert!((sum_p - 1.0).abs() < 1e-4, "task {t} probs must sum to 1");
            assert!(probs[2..].iter().all(|&p| p == 0.0));
        }

        let mut ctrl = OpsPointerController {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some("v5_synth".into()),
            ..Default::default()
        };
        assert_eq!(ctrl.schema(), Some(OPS_POINTER_SCHEMA_V5));
        assert_eq!(ctrl.early_min_tick(), OPS_POINTER_EARLY_MIN_TICK_V3);
        let early_noop = ctrl.observe_v5_early(1340, false, &nf, &gf, &mask, &ef);
        assert!(early_noop.main_push_node.is_none());
        let active = ctrl.observe_v5_early(1344, false, &nf, &gf, &mask, &ef);
        assert!(active.main_push_node.is_some());
    }

    #[test]
    fn ops_pointer_v6_schema_matchup_calibration_and_random_fallback() {
        let d = 16usize;
        let nh = 4usize;
        let ff = 16usize;
        let rh = 8usize;
        let eh = 8usize;
        let lin = |out: usize, inp: usize, val: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: (0..out).map(|i| i as f32 * 0.05).collect(),
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let mut mu_pt = vec![vec![1.0; NUM_OPS_TASKS_V2]; NUM_MATCHUPS];
        mu_pt[0][TASK_MAIN_PUSH] = 0.5;
        mu_pt[8][TASK_MAIN_PUSH] = 2.0;
        let mut mu_rt = vec![1.0; NUM_MATCHUPS];
        mu_rt[0] = 0.5;
        mu_rt[8] = 2.0;
        let mut mu_thr = vec![vec![0.45; NUM_OPS_TASKS_V2]; NUM_MATCHUPS];
        mu_thr[0][TASK_ACTIVE_RECON_TARGET] = 0.40;
        mu_thr[8][TASK_ACTIVE_RECON_TARGET] = 0.20;
        let mut mu_rbr = vec![vec![0.33; NUM_REINFORCE_MODES]; NUM_MATCHUPS];
        mu_rbr[6] = vec![0.11, 0.29, 0.60];

        let bundle = OpsPointerBundle {
            schema: OPS_POINTER_SCHEMA_V6,
            name: OPS_POINTER_NAME_V6.to_owned(),
            step_loops: OPS_POINTER_STEP_LOOPS,
            max_nodes: MAX_MAP_NODES,
            node_feat_dim: OPS_NODE_FEAT_DIM_V5,
            global_feat_dim: OPS_GLOBAL_FEAT_DIM_V6,
            edge_feat_dim: OPS_EDGE_FEAT_DIM_V4,
            node_feature_names: crate::local::map_graph::NODE_FEATURE_NAMES_V5
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            global_feature_names: crate::local::map_graph::GLOBAL_FEATURE_NAMES_V6
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            edge_feature_names: crate::local::map_graph::EDGE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            task_names: vec![
                "main_push".into(),
                "flank_backstab".into(),
                "runby_target".into(),
                "rally_hub".into(),
                "defend_anchor".into(),
                "spot_target".into(),
                "active_recon_target".into(),
                "next_expand_or_anchor_target".into(),
            ],
            reinforce_names: vec!["stream".into(), "batch_hold".into(), "divert_home".into()],
            matchup_names: MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect(),
            dims: OpsPointerDims {
                d,
                n_heads: nh,
                ff_dim: ff,
                loop_steps: 2,
                reinforce_h: rh,
                edge_h: eh,
            },
            norm: OpsPointerNorm {
                node_mean: vec![0.0; OPS_NODE_FEAT_DIM_V5],
                node_inv_std: vec![1.0; OPS_NODE_FEAT_DIM_V5],
                global_mean: vec![0.0; OPS_GLOBAL_FEAT_DIM_V6],
                global_inv_std: vec![1.0; OPS_GLOBAL_FEAT_DIM_V6],
            },
            weights: OpsPointerWeights {
                node_fc: lin(d, OPS_NODE_FEAT_DIM_V5 + OPS_GLOBAL_FEAT_DIM_V6, 0.02),
                node_ln: ln(d),
                attn_ln: ln(d),
                attn_qkv: lin(3 * d, d, 0.01),
                attn_proj: lin(d, d, 0.01),
                ffn_ln: ln(d),
                ffn_fc1: lin(ff, d, 0.01),
                ffn_fc2: lin(d, ff, 0.01),
                pointer_head: lin(NUM_OPS_TASKS_V2, 2 * d, 0.02),
                reinforce_fc: lin(rh, 2 * d + OPS_GLOBAL_FEAT_DIM_V6, 0.02),
                reinforce_ln: ln(rh),
                reinforce_head: lin(NUM_REINFORCE_MODES, rh, 0.02),
                step_emb: Some(vec![vec![0.01; d]; 2]),
                edge_fc1: Some(lin(eh, OPS_EDGE_FEAT_DIM_V4, 0.05)),
                edge_fc2: Some(lin(nh, eh, 0.05)),
            },
            calibration: OpsPointerCalibration {
                pointer_temps: vec![1.0; NUM_OPS_TASKS_V2],
                reinforce_temp: 1.0,
                phase_pointer_temps: Some(vec![vec![1.0; NUM_OPS_TASKS_V2]; NUM_PHASE_BUCKETS]),
                phase_reinforce_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                matchup_pointer_temps: Some(mu_pt),
                matchup_reinforce_temps: Some(mu_rt),
                matchup_pointer_calibrated_thresholds: Some(mu_thr),
                matchup_reinforce_base_rates: Some(mu_rbr),
            },
        };
        bundle.validate().expect("v6 ops_pointer bundle valid");

        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES];
        nf[0][0] = 1.0;
        nf[1][1] = 2.0;
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        mask[0] = 1.0;
        mask[1] = 1.0;
        let ef = [[[0.1_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];

        let mut gf_tvt = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V6];
        gf_tvt[GF_MATCHUP_TVT] = 1.0;
        let mut gf_zvz = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V6];
        gf_zvz[crate::local::map_graph::GF_MATCHUP_ZVZ] = 1.0;
        let gf_rand = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V6];

        let out_tvt = bundle.forward_v6(&nf, &gf_tvt, &mask, &ef);
        let out_zvz = bundle.forward_v6(&nf, &gf_zvz, &mask, &ef);
        let out_rand = bundle.forward_v6(&nf, &gf_rand, &mask, &ef);
        assert!(out_tvt.reinforce_probs[2] > out_rand.reinforce_probs[2]);
        assert!(out_rand.reinforce_probs[2] > out_zvz.reinforce_probs[2]);

        let mut ctrl = OpsPointerController {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some("v6_synth".into()),
            ..Default::default()
        };
        ctrl.observe_v6_early(1344, false, &nf, &gf_tvt, &mask, &ef);
        assert_eq!(ctrl.active_matchup(), Some(0));
        assert!((ctrl.pointer_threshold_or(TASK_ACTIVE_RECON_TARGET, 0.12) - 0.40).abs() < 1e-5);

        ctrl.observe_v6_early(1400, false, &nf, &gf_zvz, &mask, &ef);
        assert_eq!(ctrl.active_matchup(), Some(8));
        assert!((ctrl.pointer_threshold_or(TASK_ACTIVE_RECON_TARGET, 0.12) - 0.20).abs() < 1e-5);

        // Random unrevealed falls back cleanly to caller fallback.
        ctrl.observe_v6_early(1456, false, &nf, &gf_rand, &mask, &ef);
        assert_eq!(ctrl.active_matchup(), None);
        assert!((ctrl.pointer_threshold_or(TASK_ACTIVE_RECON_TARGET, 0.12) - 0.12).abs() < 1e-5);
        assert!(ctrl.reinforce_base_rates().is_none());
    }

    #[test]
    fn ops_pointer_v6_golden_parity() {
        let base = env::var_os("MOTHMAN_OPS_POINTER_V6_GOLDEN_DIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| {
                std::path::PathBuf::from(
                    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/w29-fight-conditions/models/ops-pointer-v6",
                )
            });
        let model_path = base.join("ops_pointer_v6.json");
        let golden_path = base.join("golden_vectors.json");
        if !model_path.exists() || !golden_path.exists() {
            return;
        }
        let (bundle, sha) =
            OpsPointerBundle::from_file(&model_path).expect("load ops_pointer_v6.json");
        assert_eq!(bundle.schema, OPS_POINTER_SCHEMA_V6);
        assert_eq!(bundle.node_feat_dim, OPS_NODE_FEAT_DIM_V5);
        assert_eq!(bundle.global_feat_dim, OPS_GLOBAL_FEAT_DIM_V6);
        assert_eq!(bundle.edge_feat_dim, OPS_EDGE_FEAT_DIM_V4);
        let expected_nf: Vec<String> = crate::local::map_graph::NODE_FEATURE_NAMES_V5
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        let expected_gf: Vec<String> = crate::local::map_graph::GLOBAL_FEATURE_NAMES_V6
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        let expected_ef: Vec<String> = crate::local::map_graph::EDGE_FEATURE_NAMES_V4
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        let expected_mu: Vec<String> = MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect();
        assert_eq!(bundle.node_feature_names, expected_nf);
        assert_eq!(bundle.global_feature_names, expected_gf);
        assert_eq!(bundle.edge_feature_names, expected_ef);
        assert_eq!(bundle.matchup_names, expected_mu);

        let gtxt = fs::read_to_string(&golden_path).expect("read v6 golden_vectors.json");
        let golden: GoldenFile = serde_json::from_str(&gtxt).expect("parse v6 golden_vectors.json");
        assert_eq!(
            sha, golden.model_sha256,
            "ops_pointer_v6 model SHA mismatch"
        );
        assert_eq!(golden.cases.len(), 32);

        let n_tasks = bundle.num_tasks();
        let mut max_diff = 0.0_f32;
        let mut unrevealed_count = 0usize;
        for (ci, case) in golden.cases.iter().enumerate() {
            assert_eq!(case.global_feats.len(), OPS_GLOBAL_FEAT_DIM_V6);
            if matchup_index_from_onehot(&case.global_feats[GF_MATCHUP_TVT..OPS_GLOBAL_FEAT_DIM_V6])
                .is_none()
            {
                unrevealed_count += 1;
            }
            let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V5]; MAX_MAP_NODES];
            for (i, row) in case.node_feats.iter().enumerate().take(MAX_MAP_NODES) {
                for (k, &v) in row.iter().enumerate().take(OPS_NODE_FEAT_DIM_V5) {
                    nf[i][k] = v;
                }
            }
            let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V6];
            gf.copy_from_slice(&case.global_feats);
            let mut mask = [0.0_f32; MAX_MAP_NODES];
            for (i, &v) in case.node_mask.iter().enumerate().take(MAX_MAP_NODES) {
                mask[i] = v;
            }
            let mut ef = [[[0.0_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];
            if let Some(raw_ef) = &case.edge_feats {
                for (i, mat) in raw_ef.iter().enumerate().take(MAX_MAP_NODES) {
                    for (j, vec) in mat.iter().enumerate().take(MAX_MAP_NODES) {
                        for (k, &v) in vec.iter().enumerate().take(OPS_EDGE_FEAT_DIM_V4) {
                            ef[i][j][k] = v;
                        }
                    }
                }
            }
            let out = bundle.forward_v6(&nf, &gf, &mask, &ef);
            for t in 0..n_tasks {
                for (i, &m) in mask.iter().enumerate() {
                    if m > 0.5 {
                        max_diff = max_diff
                            .max((out.node_logits[t][i] - case.expected.node_logits[t][i]).abs());
                    }
                    max_diff =
                        max_diff.max((out.node_probs[t][i] - case.expected.node_probs[t][i]).abs());
                }
            }
            for k in 0..NUM_REINFORCE_MODES {
                max_diff = max_diff
                    .max((out.reinforce_logits[k] - case.expected.reinforce_logits[k]).abs());
                max_diff =
                    max_diff.max((out.reinforce_probs[k] - case.expected.reinforce_probs[k]).abs());
            }
            assert!(
                max_diff < 1e-4,
                "ops_pointer_v6 golden parity failed on case {ci}: max_diff={max_diff:.6e}"
            );
        }
        assert!(
            unrevealed_count >= 2,
            "expected >=2 random_unrevealed cases, got {unrevealed_count}"
        );
        println!(
            "ops_pointer_v6 golden parity: {} cases (incl. {} random_unrevealed), max_abs_diff = {:.3e}",
            golden.cases.len(),
            unrevealed_count,
            max_diff
        );
    }

    #[test]
    fn ops_pointer_v7_schema_forward_and_backward_compat() {
        let d = 16usize;
        let nh = 4usize;
        let ff = 16usize;
        let rh = 8usize;
        let eh = 8usize;
        let lin = |out: usize, inp: usize, val: f32| LinearLayer {
            w: vec![vec![val; inp]; out],
            b: (0..out).map(|i| i as f32 * 0.05).collect(),
        };
        let ln = |dim: usize| LayerNormParams {
            w: vec![1.0; dim],
            b: vec![0.0; dim],
        };
        let bundle = OpsPointerBundle {
            schema: OPS_POINTER_SCHEMA_V7,
            name: OPS_POINTER_NAME_V7.to_owned(),
            step_loops: OPS_POINTER_STEP_LOOPS,
            max_nodes: MAX_MAP_NODES,
            node_feat_dim: OPS_NODE_FEAT_DIM_V7,
            global_feat_dim: OPS_GLOBAL_FEAT_DIM_V7,
            edge_feat_dim: OPS_EDGE_FEAT_DIM_V4,
            node_feature_names: crate::local::map_graph::NODE_FEATURE_NAMES_V7
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            global_feature_names: crate::local::map_graph::GLOBAL_FEATURE_NAMES_V7
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            edge_feature_names: crate::local::map_graph::EDGE_FEATURE_NAMES_V4
                .iter()
                .map(|&s| s.to_owned())
                .collect(),
            task_names: vec![
                "main_push".into(),
                "flank_backstab".into(),
                "runby_target".into(),
                "rally_hub".into(),
                "defend_anchor".into(),
                "spot_target".into(),
                "active_recon_target".into(),
                "next_expand_or_anchor_target".into(),
            ],
            reinforce_names: vec!["stream".into(), "batch_hold".into(), "divert_home".into()],
            matchup_names: MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect(),
            dims: OpsPointerDims {
                d,
                n_heads: nh,
                ff_dim: ff,
                loop_steps: 2,
                reinforce_h: rh,
                edge_h: eh,
            },
            norm: OpsPointerNorm {
                node_mean: vec![0.0; OPS_NODE_FEAT_DIM_V7],
                node_inv_std: vec![1.0; OPS_NODE_FEAT_DIM_V7],
                global_mean: vec![0.0; OPS_GLOBAL_FEAT_DIM_V7],
                global_inv_std: vec![1.0; OPS_GLOBAL_FEAT_DIM_V7],
            },
            weights: OpsPointerWeights {
                node_fc: lin(d, OPS_NODE_FEAT_DIM_V7 + OPS_GLOBAL_FEAT_DIM_V7, 0.02),
                node_ln: ln(d),
                attn_ln: ln(d),
                attn_qkv: lin(3 * d, d, 0.01),
                attn_proj: lin(d, d, 0.01),
                ffn_ln: ln(d),
                ffn_fc1: lin(ff, d, 0.01),
                ffn_fc2: lin(d, ff, 0.01),
                pointer_head: lin(NUM_OPS_TASKS_V2, 2 * d, 0.02),
                reinforce_fc: lin(rh, 2 * d + OPS_GLOBAL_FEAT_DIM_V7, 0.02),
                reinforce_ln: ln(rh),
                reinforce_head: lin(NUM_REINFORCE_MODES, rh, 0.02),
                step_emb: Some(vec![vec![0.01; d]; 2]),
                edge_fc1: Some(lin(eh, OPS_EDGE_FEAT_DIM_V4, 0.05)),
                edge_fc2: Some(lin(nh, eh, 0.05)),
            },
            calibration: OpsPointerCalibration {
                pointer_temps: vec![1.0; NUM_OPS_TASKS_V2],
                reinforce_temp: 1.0,
                phase_pointer_temps: Some(vec![vec![1.0; NUM_OPS_TASKS_V2]; NUM_PHASE_BUCKETS]),
                phase_reinforce_temps: Some(vec![1.0; NUM_PHASE_BUCKETS]),
                matchup_pointer_temps: Some(vec![vec![1.0; NUM_OPS_TASKS_V2]; NUM_MATCHUPS]),
                matchup_reinforce_temps: Some(vec![1.0; NUM_MATCHUPS]),
                matchup_pointer_calibrated_thresholds: Some(vec![
                    vec![0.35; NUM_OPS_TASKS_V2];
                    NUM_MATCHUPS
                ]),
                matchup_reinforce_base_rates: Some(vec![
                    vec![0.33; NUM_REINFORCE_MODES];
                    NUM_MATCHUPS
                ]),
            },
        };
        bundle.validate().expect("v7 ops_pointer bundle valid");

        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES];
        nf[0][crate::local::map_graph::NF_OWN_CREEP_COVERAGE_FRAC] = 1.0;
        nf[0][crate::local::map_graph::NF_OWN_VISION_ONLY_NORM] = 0.67;
        nf[0][crate::local::map_graph::NF_OWN_ARMY_SPREAD_RADIUS_NORM] = 0.40;
        nf[1][crate::local::map_graph::NF_NODE_OBS_ENEMY_LOSS_60S] = 0.50;
        nf[1][crate::local::map_graph::NF_NODE_NET_TRADE_60S] = 0.60;
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V7];
        gf[crate::local::map_graph::GF_MATCHUP_ZVT] = 1.0;
        gf[crate::local::map_graph::GF_OWN_ARMY_ON_CREEP_FRAC] = 0.80;
        gf[crate::local::map_graph::GF_OWN_CREEP_FORWARD_REACH_NORM] = 0.45;
        gf[crate::local::map_graph::GF_OWN_ARMY_COHESION_FRAC] = 0.90;
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        mask[0] = 1.0;
        mask[1] = 1.0;
        let ef = [[[0.1_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];

        let out = bundle.forward_v7(&nf, &gf, &mask, &ef);
        assert_eq!(out.node_probs.len(), NUM_OPS_TASKS_V2);
        for (t, probs) in out.node_probs.iter().enumerate() {
            let sum_p: f32 = probs.iter().sum();
            assert!((sum_p - 1.0).abs() < 1e-4, "v7 task {t} probs sum={sum_p}");
            assert!(probs[2..].iter().all(|&p| p == 0.0));
        }

        let mut ctrl = OpsPointerController {
            model: Some(Arc::new(bundle)),
            weights_sha256: Some("v7_synth".into()),
            ..Default::default()
        };
        assert_eq!(ctrl.schema(), Some(OPS_POINTER_SCHEMA_V7));
        assert_eq!(ctrl.early_min_tick(), OPS_POINTER_EARLY_MIN_TICK_V3);
        let noop = ctrl.observe_v7_early(1340, false, &nf, &gf, &mask, &ef);
        assert!(noop.main_push_node.is_none());
        let adv = ctrl.observe_v7_early(1344, false, &nf, &gf, &mask, &ef);
        assert!(adv.active && adv.main_push_node.is_some());
        assert_eq!(ctrl.active_matchup(), Some(6)); // ZvT
        assert!((ctrl.pointer_threshold_or(TASK_ACTIVE_RECON_TARGET, 0.12) - 0.35).abs() < 1e-5);
    }

    #[test]
    #[ignore = "B7 golden parity: set MOTHMAN_OPS_POINTER_V7_GOLDEN_DIR once v7 bundle is exported"]
    fn ops_pointer_v7_golden_parity() {
        let base = env::var_os("MOTHMAN_OPS_POINTER_V7_GOLDEN_DIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| {
                std::path::PathBuf::from(
                    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/w35-v10-v7/models/ops-pointer-v7",
                )
            });
        let model_path = base.join("ops_pointer_v7.json");
        let golden_path = base.join("golden_vectors.json");
        if !model_path.exists() || !golden_path.exists() {
            return;
        }
        let (bundle, sha) =
            OpsPointerBundle::from_file(&model_path).expect("load ops_pointer_v7.json");
        assert_eq!(bundle.schema, OPS_POINTER_SCHEMA_V7);
        assert_eq!(bundle.node_feat_dim, OPS_NODE_FEAT_DIM_V7);
        assert_eq!(bundle.global_feat_dim, OPS_GLOBAL_FEAT_DIM_V7);
        assert_eq!(bundle.edge_feat_dim, OPS_EDGE_FEAT_DIM_V4);
        let expected_nf: Vec<String> = crate::local::map_graph::NODE_FEATURE_NAMES_V7
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        let expected_gf: Vec<String> = crate::local::map_graph::GLOBAL_FEATURE_NAMES_V7
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        let expected_ef: Vec<String> = crate::local::map_graph::EDGE_FEATURE_NAMES_V4
            .iter()
            .map(|&s| s.to_owned())
            .collect();
        let expected_mu: Vec<String> = MATCHUP_NAMES.iter().map(|&s| s.to_owned()).collect();
        assert_eq!(bundle.node_feature_names, expected_nf);
        assert_eq!(bundle.global_feature_names, expected_gf);
        assert_eq!(bundle.edge_feature_names, expected_ef);
        assert_eq!(bundle.matchup_names, expected_mu);

        let gtxt = fs::read_to_string(&golden_path).expect("read v7 golden_vectors.json");
        let golden: GoldenFile = serde_json::from_str(&gtxt).expect("parse v7 golden_vectors.json");
        assert_eq!(
            sha, golden.model_sha256,
            "ops_pointer_v7 model SHA mismatch"
        );
        assert!(golden.cases.len() >= 16);

        let n_tasks = bundle.num_tasks();
        let mut max_diff = 0.0_f32;
        let mut unrevealed_count = 0usize;
        for (ci, case) in golden.cases.iter().enumerate() {
            assert_eq!(case.global_feats.len(), OPS_GLOBAL_FEAT_DIM_V7);
            if matchup_index_from_onehot(&case.global_feats[GF_MATCHUP_TVT..OPS_GLOBAL_FEAT_DIM_V6])
                .is_none()
            {
                unrevealed_count += 1;
            }
            let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V7]; MAX_MAP_NODES];
            for (i, row) in case.node_feats.iter().enumerate().take(MAX_MAP_NODES) {
                for (k, &v) in row.iter().enumerate().take(OPS_NODE_FEAT_DIM_V7) {
                    nf[i][k] = v;
                }
            }
            let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V7];
            gf.copy_from_slice(&case.global_feats);
            let mut mask = [0.0_f32; MAX_MAP_NODES];
            for (i, &v) in case.node_mask.iter().enumerate().take(MAX_MAP_NODES) {
                mask[i] = v;
            }
            let mut ef = [[[0.0_f32; OPS_EDGE_FEAT_DIM_V4]; MAX_MAP_NODES]; MAX_MAP_NODES];
            if let Some(raw_ef) = &case.edge_feats {
                for (i, mat) in raw_ef.iter().enumerate().take(MAX_MAP_NODES) {
                    for (j, vec) in mat.iter().enumerate().take(MAX_MAP_NODES) {
                        for (k, &v) in vec.iter().enumerate().take(OPS_EDGE_FEAT_DIM_V4) {
                            ef[i][j][k] = v;
                        }
                    }
                }
            }
            let out = bundle.forward_v7(&nf, &gf, &mask, &ef);
            for t in 0..n_tasks {
                for (i, &m) in mask.iter().enumerate() {
                    if m > 0.5 {
                        max_diff = max_diff
                            .max((out.node_logits[t][i] - case.expected.node_logits[t][i]).abs());
                    }
                    max_diff =
                        max_diff.max((out.node_probs[t][i] - case.expected.node_probs[t][i]).abs());
                }
            }
            for k in 0..NUM_REINFORCE_MODES {
                max_diff = max_diff
                    .max((out.reinforce_logits[k] - case.expected.reinforce_logits[k]).abs());
                max_diff =
                    max_diff.max((out.reinforce_probs[k] - case.expected.reinforce_probs[k]).abs());
            }
            assert!(
                max_diff < 1e-4,
                "ops_pointer_v7 golden parity failed on case {ci}: max_diff={max_diff:.6e}"
            );
        }
        println!(
            "ops_pointer_v7 golden parity: {} cases (incl. {} random_unrevealed), max_abs_diff = {:.3e}",
            golden.cases.len(),
            unrevealed_count,
            max_diff
        );
    }
}
