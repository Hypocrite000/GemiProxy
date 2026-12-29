mod dns;
mod ipc;
mod pf;
mod proxy;

use ipc::{run_conflict_watchdog, run_ipc_server, DaemonController, SOCKET_PATH};
use pf::force_cleanup_all;
use std::env;
use std::fs;
use std::sync::Arc;
use tokio::sync::Mutex;

#[tokio::main]
async fn main() {
    let args: Vec<String> = env::args().collect();

    if args.iter().any(|a| a == "--clean") {
        force_cleanup_all();
        let _ = fs::remove_file(SOCKET_PATH);
        eprintln!("GemiProxy cleanup complete.");
        return;
    }

    if args.iter().any(|a| a == "--run") {
        // Standalone foreground CLI mode:
        // `sudo gemiproxyd --run [--proxy http://127.0.0.1:7897] [--domains robinfrontend-pa.googleapis.com,aicode.googleapis.com]`
        let upstream = args
            .windows(2)
            .find(|w| w[0] == "--proxy")
            .map(|w| w[1].clone())
            .or_else(|| Some("auto".to_string()));
        let domains = args
            .windows(2)
            .find(|w| w[0] == "--domains")
            .map(|w| {
                w[1].split(',')
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
            });
        let ctrl = Arc::new(Mutex::new(DaemonController::new()));
        if let Err(e) = ctrl.lock().await.enable(upstream, domains).await {
            eprintln!("Failed to start GemiProxy: {}", e);
            std::process::exit(1);
        }
        let cidr = ctrl.lock().await.current_subnet().cidr();
        eprintln!(
            "GemiProxy running in foreground (Fake-IP: {}). Press Ctrl+C to stop and clean up.",
            cidr
        );
        let watchdog = tokio::spawn(run_conflict_watchdog(Arc::clone(&ctrl)));
        wait_for_shutdown_signal().await;
        watchdog.abort();
        ctrl.lock().await.disable().await;
        return;
    }

    // Default: LaunchDaemon IPC mode (--daemon)
    // Clean any stale rules from a previous unexpected crash.
    force_cleanup_all();

    let ctrl = Arc::new(Mutex::new(DaemonController::new()));
    let ctrl_ipc = Arc::clone(&ctrl);
    let watchdog = tokio::spawn(run_conflict_watchdog(Arc::clone(&ctrl)));

    tokio::select! {
        res = run_ipc_server(ctrl_ipc) => {
            if let Err(e) = res {
                eprintln!("IPC server exited with error: {}", e);
            }
        }
        _ = wait_for_shutdown_signal() => {
            eprintln!("Shutting down gemiproxyd...");
        }
    }

    watchdog.abort();
    ctrl.lock().await.disable().await;
    let _ = fs::remove_file(SOCKET_PATH);
}

async fn wait_for_shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };

    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sig.recv().await;
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
}
