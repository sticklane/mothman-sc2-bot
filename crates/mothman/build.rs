use std::env;
use std::fs;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=MOTHMAN_PRO_EMBED_WEIGHTS");
    println!("cargo:rerun-if-env-changed=MOTHMAN_MACRO_META_EMBED_WEIGHTS");
    println!("cargo:rerun-if-env-changed=MOTHMAN_OPS_POINTER_EMBED_WEIGHTS");
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR set by cargo"));
    let dest = out_dir.join("embedded_pro_combat_v2.json");
    let is_release = env::var("PROFILE").as_deref() == Ok("release");
    let pro_feature = env::var_os("CARGO_FEATURE_PRO_HYBRID").is_some()
        || env::var_os("CARGO_FEATURE_PRO_SPARRING").is_some();
    if let Ok(src) = env::var("MOTHMAN_PRO_EMBED_WEIGHTS")
        && !src.trim().is_empty()
    {
        println!("cargo:rerun-if-changed={src}");
        let meta = fs::metadata(&src).unwrap_or_else(|e| {
            panic!("MOTHMAN_PRO_EMBED_WEIGHTS points to unreadable file {src}: {e}")
        });
        assert!(
            meta.len() > 0,
            "MOTHMAN_PRO_EMBED_WEIGHTS points to an empty file: {src}"
        );
        fs::copy(&src, &dest)
            .unwrap_or_else(|e| panic!("failed to copy MOTHMAN_PRO_EMBED_WEIGHTS from {src}: {e}"));
    } else if is_release && pro_feature {
        panic!(
            "release build with pro-sparring/pro-hybrid requires non-empty MOTHMAN_PRO_EMBED_WEIGHTS"
        );
    } else {
        fs::write(&dest, "").expect("write empty embedded weights placeholder");
    }

    let meta_dest = out_dir.join("embedded_macro_meta_v1.json");
    if let Ok(src) = env::var("MOTHMAN_MACRO_META_EMBED_WEIGHTS")
        && !src.trim().is_empty()
    {
        println!("cargo:rerun-if-changed={src}");
        let meta = fs::metadata(&src).unwrap_or_else(|e| {
            panic!("MOTHMAN_MACRO_META_EMBED_WEIGHTS points to unreadable file {src}: {e}")
        });
        assert!(
            meta.len() > 0,
            "MOTHMAN_MACRO_META_EMBED_WEIGHTS points to an empty file: {src}"
        );
        fs::copy(&src, &meta_dest).unwrap_or_else(|e| {
            panic!("failed to copy MOTHMAN_MACRO_META_EMBED_WEIGHTS from {src}: {e}")
        });
    } else {
        fs::write(&meta_dest, "").expect("write empty embedded macro_meta placeholder");
    }

    let ops_dest = out_dir.join("embedded_ops_pointer_v1.json");
    if let Ok(src) = env::var("MOTHMAN_OPS_POINTER_EMBED_WEIGHTS")
        && !src.trim().is_empty()
    {
        println!("cargo:rerun-if-changed={src}");
        let meta = fs::metadata(&src).unwrap_or_else(|e| {
            panic!("MOTHMAN_OPS_POINTER_EMBED_WEIGHTS points to unreadable file {src}: {e}")
        });
        assert!(
            meta.len() > 0,
            "MOTHMAN_OPS_POINTER_EMBED_WEIGHTS points to an empty file: {src}"
        );
        fs::copy(&src, &ops_dest).unwrap_or_else(|e| {
            panic!("failed to copy MOTHMAN_OPS_POINTER_EMBED_WEIGHTS from {src}: {e}")
        });
    } else {
        fs::write(&ops_dest, "").expect("write empty embedded ops_pointer placeholder");
    }
}
