use std::os::unix::fs::symlink;
use std::path::Path;

fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("linux") {
        return; // Host tests do not open or link the Ubuntu PulseAudio backend.
    }
    let out = std::env::var("OUT_DIR").unwrap();
    let libdir = Path::new("/usr/lib/arm-linux-gnueabihf");
    for (name, soname) in [
        ("libpulse-simple.so", "libpulse-simple.so.0"),
        ("libpulse.so", "libpulse.so.0"),
    ] {
        let dest = Path::new(&out).join(name);
        let _ = std::fs::remove_file(&dest);
        let src = libdir.join(soname);
        if src.exists() {
            let _ = symlink(&src, &dest);
        }
    }
    println!("cargo:rustc-link-search=native={out}");
    println!("cargo:rustc-link-lib=dylib=pulse-simple");
    println!("cargo:rustc-link-lib=dylib=pulse");
}
