fn capacity(name: &str, default: usize, max: usize) -> usize {
    println!("cargo:rerun-if-env-changed={name}");
    let value = std::env::var(name).map_or(default, |s| s.parse().expect("invalid memory size"));
    assert!(
        value.is_power_of_two() && (default..=max).contains(&value),
        "{name} must be a power of two in {default}..={max}"
    );
    value
}

fn main() {
    let nam = capacity("REKURSIV_NAM_WORDS", 256, 4096);
    let stack = capacity("REKURSIV_STACK_WORDS", 32, 1024);
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::write(
        out.join("capacity.rs"),
        format!("pub const NAM_WORDS: usize = {nam};\npub const STACK_WORDS: usize = {stack};\n"),
    )
    .unwrap();
    let root = std::path::Path::new("../../vendor/softfloat/source");
    let specialization = root.join("ARM-VFPv2-defaultNaN");
    let mut build = cc::Build::new();
    build
        .flag_if_supported("-Wno-unused-parameter")
        .flag_if_supported("-Wno-unused-label")
        .include("reference")
        .include(root.join("include"))
        .include(&specialization)
        .define("SOFTFLOAT_FAST_INT64", None)
        .define("INLINE_LEVEL", "5");
    let mut files: Vec<_> = std::fs::read_dir(root)
        .unwrap()
        .chain(std::fs::read_dir(&specialization).unwrap())
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|e| e == "c"))
        .collect();
    files.sort();
    build
        .files(files)
        .file("reference/float.c")
        .compile("rekursiv_float_reference");
    println!("cargo:rerun-if-changed=reference");
    println!("cargo:rerun-if-changed=../../vendor/softfloat");
}
