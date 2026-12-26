//! AirSIM for Ubuntu Touch: localhost JSON backend + qmlscene UI.
//!
//! Ubuntu Touch's splash tracks the PID that click launched. That PID must
//! become `qmlscene` (via `exec`) so the Mir surface belongs to the app
//! process. The Rust backend is started as a child with `--no-ui` and dies
//! with the UI through `PR_SET_PDEATHSIG`.

mod api;

use airsim_client::App;
use api::Api;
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
        let session = spawn_backend_child(&args).unwrap_or_else(|e| {
            eprintln!("[airsim] failed to start backend: {e}");
            std::process::exit(1);
        });
        exec_qmlscene(&session);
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
    let handoff = !args.no_ui || std::env::var_os("AIRSIM_REPORT_SESSION").is_some();
    if handoff {
        // Never persist a caller-supplied API credential in a UI handoff.
        std::env::remove_var("AIRSIM_API_TOKEN");
    }
    let app = Arc::new(App::open(data_dir.clone(), args.mock_server));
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
    let session = if handoff {
        let path =
            write_session(&data_dir, port, api.auth_token()).expect("create private UI session");
        let cleanup = path.clone();
        let backend = Arc::clone(&api);
        std::thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(45);
            while !backend.ui_ready() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(100));
            }
            let _ = std::fs::remove_file(cleanup);
        });
        Some(path)
    } else {
        None
    };
    if std::env::var_os("AIRSIM_REPORT_SESSION").is_some() {
        println!("{}", serde_json::to_string(&session).unwrap());
    } else if std::env::var_os("AIRSIM_REPORT_PORT").is_some() {
        println!("{port}");
    }

    let mut child: Option<Child> = None;
    if !args.no_ui {
        match launch_ui(session.as_ref().unwrap()) {
            Ok(c) => child = Some(c),
            Err(e) => {
                if let Some(path) = session {
                    let _ = std::fs::remove_file(path);
                }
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
    if let Some(path) = session {
        let _ = std::fs::remove_file(path);
    }
    std::process::exit(exit_code);
}

// Qt 5 on Ubuntu Touch reads this short-lived file from the app's own data
// directory. Neither the bearer nor the port is taken from a process listing.
fn write_session(dir: &Path, port: u16, token: &str) -> std::io::Result<PathBuf> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let path = dir
        .canonicalize()?
        .join(format!(".airsim-ui-{}.json", uuid::Uuid::new_v4()));
    let mut file = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path)?;
    let body = serde_json::json!({"port":port, "token":token}).to_string();
    if let Err(error) = file.write_all(body.as_bytes()) {
        let _ = std::fs::remove_file(&path);
        return Err(error);
    }
    Ok(path)
}

fn set_parent_death_signal() {
    #[cfg(target_os = "linux")]
    unsafe {
        libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM, 0, 0, 0);
    }
}

// A successful TCP connect is not proof that *our* child bound the port.
// Obtain the private session path from our child before launching QML.
fn spawn_backend_child(args: &Args) -> std::io::Result<PathBuf> {
    use std::io::{BufRead, BufReader, Error, ErrorKind};
    let exe = std::env::current_exe()?;
    let mut command = Command::new(exe);
    command.arg("--no-ui");
    if let Some(port) = args.port {
        command.arg("--port").arg(port.to_string());
    }
    if let Some(dir) = &args.data_dir {
        command.arg("--data-dir").arg(dir);
    }
    if args.mock_server {
        command.arg("--mock-server");
    }
    command
        .env_remove("AIRSIM_API_TOKEN")
        .env("AIRSIM_REPORT_SESSION", "1")
        .stdout(Stdio::piped())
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
    let mut child = command.spawn()?;
    let pipe = child.stdout.take().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        if BufReader::new(pipe).read_line(&mut line).is_ok() {
            if let Ok(path) = serde_json::from_str::<PathBuf>(&line) {
                let _ = tx.send(path);
            }
        }
    });
    match rx.recv_timeout(Duration::from_secs(12)) {
        Ok(path) if path.is_absolute() && path.is_file() && child.try_wait()?.is_none() => Ok(path),
        _ => {
            let _ = child.kill();
            let _ = child.wait();
            Err(Error::new(ErrorKind::NotConnected, "backend did not bind"))
        }
    }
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

fn launch_ui(session: &Path) -> std::io::Result<Child> {
    let qml = resolve_qml_entry()?;
    eprintln!(
        "[ui] launching qmlscene {} (QPA={:?} BACKEND={:?})",
        qml.display(),
        std::env::var("QT_QPA_PLATFORM"),
        std::env::var("QT_QUICK_BACKEND")
    );
    qml_command(&qml, session).spawn()
}

fn exec_qmlscene(session: &Path) -> ! {
    let qml = match resolve_qml_entry() {
        Ok(qml) => qml,
        Err(e) => {
            let _ = std::fs::remove_file(session);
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
    let mut command = qml_command(&qml, session);
    let error = command.exec();
    let _ = std::fs::remove_file(session);
    eprintln!("[airsim] failed to exec qmlscene: {error}");
    std::process::exit(1);
}

fn qml_command(qml: &Path, session: &Path) -> Command {
    let mut command = Command::new("qmlscene");
    command
        .arg("-qt5")
        .arg(qml)
        .arg("--")
        .arg(format!("--airsim-session={}", session.display()))
        .env_remove("AIRSIM_REPORT_SESSION")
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
    fn qml_command_hides_bearer_and_uses_a_private_session() {
        use std::os::unix::fs::PermissionsExt;
        let path = write_session(&std::env::temp_dir(), 48340, "test-bearer").unwrap();
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let body: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(body["port"], 48340);
        assert_eq!(body["token"], "test-bearer");
        let command = qml_command(Path::new("Main.qml"), &path);
        assert!(command
            .get_args()
            .all(|arg| !arg.to_string_lossy().contains("test-bearer")));
        assert_eq!(
            command.get_args().last().unwrap().to_string_lossy(),
            format!("--airsim-session={}", path.display())
        );
        std::fs::remove_file(path).unwrap();
    }
}
