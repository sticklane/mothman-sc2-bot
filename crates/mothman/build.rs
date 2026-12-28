use std::env;
use std::fs;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=MOTHMAN_PRO_EMBED_WEIGHTS");
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR set by cargo"));
    let dest = out_dir.join("embedded_pro_combat_v2.json");
    if let Ok(src) = env::var("MOTHMAN_PRO_EMBED_WEIGHTS")
        && !src.trim().is_empty()
    {
        println!("cargo:rerun-if-changed={src}");
        fs::copy(&src, &dest)
            .unwrap_or_else(|e| panic!("failed to copy MOTHMAN_PRO_EMBED_WEIGHTS from {src}: {e}"));
    } else {
        fs::write(&dest, "").expect("write empty embedded weights placeholder");
    }
}
