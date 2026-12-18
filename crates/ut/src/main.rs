//! AirSIM for Ubuntu Touch: localhost JSON backend + qmlscene UI.
//!
//! Ubuntu Touch's splash tracks the PID that click launched. That PID must
//! become `qmlscene` (via `exec`) so the Mir surface belongs to the app
//! process. The Rust backend is started as a child with `--no-ui` and dies
//! with the UI through `PR_SET_PDEATHSIG`.

mod api;

use api::Api;
use airsim_client::App;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

const DEFAULT_APP_ID: &str = "com.tooktang.airsim_AirSIM";
const DEFAULT_PORT_ENV: &str = "AIRSIM_API_PORT";

struct Args {
    data_dir: Option<PathBuf>,
    port: Option<u16>,
    no_ui: bool,
    smoke_test: Option<Option<u64>>,
    mock_server: bool,
}

fn parse_args() -> Args {
    let mut args = Args {
        data_dir: None,
        port: None,
        no_ui: false,
        smoke_test: None,
        mock_server: false,
    };
    let mut it = std::env::args().skip(1).peekable();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--data-dir" => args.data_dir = it.next().map(PathBuf::from),
            "--port" => args.port = it.next().and_then(|v| v.parse().ok()),
            "--no-ui" => args.no_ui = true,
            "--mock-server" => args.mock_server = true,
            "--smoke-test" => {
                args.smoke_test = Some(None);
                if it
                    .peek()
                    .and_then(|value| value.parse::<u64>().ok())
                    .is_some()
                {
                    let seconds = it.next().and_then(|value| value.parse::<u64>().ok());
                    args.smoke_test = Some(seconds);
                }
            }
            "--help" | "-h" => {
                print_usage();
                std::process::exit(0);
            }
            other => {
                eprintln!("[airsim] unknown argument: {other}");
                print_usage();
                std::process::exit(2);
            }
        }
    }
    args
}

fn print_usage() {
    eprintln!(
        "usage: airsim-ut [--data-dir DIR] [--port N] [--no-ui] [--mock-server]\n\
         [--smoke-test [SECONDS]]\n\
         \n\
         Serves the QML UI over a local HTTP bridge and launches qmlscene.\n\
         Data defaults to $XDG_DATA_HOME/com.tooktang.airsim."
    );
}

fn resolve_data_dir(cli: Option<PathBuf>) -> PathBuf {
    cli.or_else(|| std::env::var("AIRSIM_DATA_DIR").ok().map(PathBuf::from))
        .unwrap_or_else(|| {
            let base = std::env::var("XDG_DATA_HOME")
                .ok()
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
                .or_else(|| {
                    std::env::var("HOME")
                        .ok()
                        .map(|h| PathBuf::from(h).join(".local/share"))
                })
                .unwrap_or_else(|| PathBuf::from("."));
            base.join("com.tooktang.airsim")
        })
}

fn main() {
    set_parent_death_signal();
    std::env::set_var("PULSE_PROP_media.role", "phone");
    std::env::set_var("PULSE_PROP_application.name", "AirSIM");
    std::env::set_var("PULSE_PROP_media.name", "Voice");
    let args = parse_args();

    if !args.no_ui && args.smoke_test.is_none() {
        let token = api_token();
        let port = match args.port.or_else(|| {
            std::env::var(DEFAULT_PORT_ENV)
                .ok()
                .and_then(|v| v.parse().ok())
        }) {
            Some(port) => port,
            None => find_available_api_port().unwrap_or(0),
        };
        if port == 0 {
            eprintln!("[airsim] no local API port available");
            std::process::exit(1);
        }
        if let Err(e) = spawn_backend_child(&args, port, &token) {
            eprintln!("[airsim] failed to start backend: {e}");
            std::process::exit(1);
        }
        if !wait_for_port(port, Duration::from_secs(12)) {
            eprintln!("[airsim] backend did not bind 127.0.0.1:{port}");
            std::process::exit(1);
        }
        exec_qmlscene(port, &token);
    }

    if matches!(
        std::env::var("QT_QPA_PLATFORM").as_deref(),
        Ok("offscreen") | Ok("minimal")
    ) && std::env::var("QT_QUICK_BACKEND").is_err()
    {
        std::env::set_var("QT_QUICK_BACKEND", "software");
    }

    let data_dir = resolve_data_dir(args.data_dir.clone());
    std::fs::create_dir_all(&data_dir).expect("create data dir");
    let app = Arc::new(App::open(data_dir, args.mock_server));
    let dump_tree = std::env::var("AIRSIM_DUMP_TREE")
        .map(|v| !v.is_empty() && v != "0")
        .unwrap_or(false);
    let api = Arc::new(Api::new(app, dump_tree));
    let requested = args.port.or_else(|| {
        std::env::var(DEFAULT_PORT_ENV)
            .ok()
            .and_then(|v| v.parse().ok())
    });
    let port = api.serve(requested).expect("bind api port");
    eprintln!("[backend] listening on http://127.0.0.1:{port}");

    let mut child: Option<Child> = None;
    if !args.no_ui {
        match launch_ui(port, api.auth_token()) {
            Ok(c) => child = Some(c),
            Err(e) => {
                eprintln!("[airsim] failed to launch qmlscene: {e}");
                std::process::exit(1);
            }
        }
    }

    let exit_code = wait_loop(&api, child.as_mut(), args.smoke_test);
    if let Some(mut c) = child {
        let _ = c.kill();
        let _ = c.wait();
    }
    std::process::exit(exit_code);
}

fn api_token() -> String {
    std::env::var("AIRSIM_API_TOKEN")
        .ok()
        .filter(|v| !v.trim().is_empty())
        .unwrap_or_else(|| {
            format!(
                "{}{}",
                uuid::Uuid::new_v4().simple(),
                uuid::Uuid::new_v4().simple()
            )
        })
}

fn set_parent_death_signal() {
    #[cfg(target_os = "linux")]
    unsafe {
        libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM, 0, 0, 0);
    }
}

fn find_available_api_port() -> Option<u16> {
    for port in 48340..=48355 {
        if let Ok(listener) = std::net::TcpListener::bind(("127.0.0.1", port)) {
            drop(listener);
            return Some(port);
        }
    }
    std::net::TcpListener::bind("127.0.0.1:0")
        .ok()
        .and_then(|listener| listener.local_addr().ok().map(|addr| addr.port()))
}

fn wait_for_port(port: u16, timeout: Duration) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        if std::net::TcpStream::connect(("127.0.0.1", port)).is_ok() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

fn spawn_backend_child(args: &Args, port: u16, token: &str) -> std::io::Result<Child> {
    let exe = std::env::current_exe()?;
    let mut command = Command::new(exe);
    command.arg("--no-ui").arg("--port").arg(port.to_string());
    if let Some(dir) = &args.data_dir {
        command.arg("--data-dir").arg(dir);
    }
    if args.mock_server {
        command.arg("--mock-server");
    }
    command
        .env("AIRSIM_API_TOKEN", token)
        .stdin(Stdio::null());
    #[cfg(target_os = "linux")]
    unsafe {
        command.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM, 0, 0, 0);
            if libc::getppid() == 1 {
                libc::_exit(1);
            }
            Ok(())
        });
    }
    command.spawn()
}

fn wait_loop(api: &Arc<Api>, child: Option<&mut Child>, smoke: Option<Option<u64>>) -> i32 {
    match smoke {
        None => match child {
            Some(c) => match c.wait() {
                Ok(status) => status.code().unwrap_or(0),
                Err(_) => 1,
            },
            None => loop {
                std::thread::sleep(Duration::from_secs(3600));
            },
        },
        Some(secs_opt) => {
            let secs = secs_opt.unwrap_or(12).min(60);
            let deadline = Instant::now() + Duration::from_secs(secs + 5);
            while !api.ui_ready() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(100));
            }
            let ready = api.ui_ready();
            eprintln!("[smoke] ui_ready={ready}");
            if let Some(c) = child {
                let start = Instant::now();
                while Instant::now() - start < Duration::from_secs(secs) {
                    match c.try_wait() {
                        Ok(Some(status)) => {
                            eprintln!("[smoke] ui exited early: {status}");
                            return 4;
                        }
                        Ok(None) => std::thread::sleep(Duration::from_millis(200)),
                        Err(e) => {
                            eprintln!("[smoke] try_wait failed: {e}");
                            break;
                        }
                    }
                }
            } else {
                std::thread::sleep(Duration::from_secs(secs));
            }
            if ready {
                0
            } else {
                3
            }
        }
    }
}

fn launch_ui(port: u16, auth_token: &str) -> std::io::Result<Child> {
    let qml = resolve_qml_entry()?;
    eprintln!(
        "[ui] launching qmlscene {} (QPA={:?} BACKEND={:?})",
        qml.display(),
        std::env::var("QT_QPA_PLATFORM"),
        std::env::var("QT_QUICK_BACKEND")
    );
    qml_command(&qml, port, auth_token).spawn()
}

fn exec_qmlscene(port: u16, auth_token: &str) -> ! {
    let qml = match resolve_qml_entry() {
        Ok(qml) => qml,
        Err(e) => {
            eprintln!("[airsim] {e}");
            std::process::exit(1);
        }
    };
    eprintln!(
        "[ui] exec qmlscene {} (QPA={:?} BACKEND={:?})",
        qml.display(),
        std::env::var("QT_QPA_PLATFORM"),
        std::env::var("QT_QUICK_BACKEND")
    );
    let mut command = qml_command(&qml, port, auth_token);
    let error = command.exec();
    eprintln!("[airsim] failed to exec qmlscene: {error}");
    std::process::exit(1);
}

fn qml_command(qml: &Path, port: u16, auth_token: &str) -> Command {
    let mut command = Command::new("qmlscene");
    command
        .arg("-qt5")
        .arg(qml)
        .arg("--")
        .arg(format!("--airsim-api-port={port}"))
        .arg(format!("--airsim-api-token={auth_token}"))
        .env_remove("AIRSIM_API_TOKEN")
        .env_remove("QML_XHR_DUMP")
        .env(
            "APP_ID",
            std::env::var("APP_ID").unwrap_or_else(|_| DEFAULT_APP_ID.to_string()),
        );
    command
}

fn resolve_qml_entry() -> std::io::Result<PathBuf> {
    if let Ok(dir) = std::env::var("AIRSIM_QML_DIR") {
        let p = PathBuf::from(dir).join("Main.qml");
        if p.exists() {
            return Ok(p);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(parent) = exe.parent().and_then(|p| p.parent()) {
            let p = parent.join("qml/Main.qml");
            if p.exists() {
                return Ok(p);
            }
        }
    }
    let p = PathBuf::from("qml/Main.qml");
    if p.exists() {
        return Ok(p);
    }
    let p = PathBuf::from("crates/ut/qml/Main.qml");
    if p.exists() {
        return Ok(p);
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::NotFound,
        "qml/Main.qml not found (set AIRSIM_QML_DIR)",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qml_command_transports_port_and_token_on_argv() {
        let command = qml_command(Path::new("Main.qml"), 48340, "secret-token");
        let args: Vec<_> = command
            .get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            args,
            vec![
                "-qt5",
                "Main.qml",
                "--",
                "--airsim-api-port=48340",
                "--airsim-api-token=secret-token"
            ]
        );
    }
}
