//! MOONSHINE RP Dedicated Server CLI (`moonshine-server.exe`).

mod config;
mod http;
mod server;

use std::io::{self, BufRead};
use std::path::PathBuf;
use std::sync::mpsc;

use anyhow::Result;
use clap::{Parser, Subcommand};

use crate::config::{ServerConfig, create_resource_dir, default_ports, init_server_dir, load_resources};
use crate::server::RpServer;

#[derive(Parser)]
#[command(
    name = "moonshine-server",
    version,
    about = "MOONSHINE RP Server — instant GTA VI private RP hosting & modular resource sync"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Scaffold a ready-to-run RP server directory with starter `base-rp` resource in <1 second.
    Init {
        /// Target folder for the new RP server.
        dir: PathBuf,
        #[arg(long, default_value = "MOONSHINE Vice RP")]
        name: String,
        #[arg(long, default_value = "Private GTA VI Roleplay & Modding Server")]
        description: String,
        #[arg(long, default_value = "Freeroam RP")]
        gamemode: String,
        #[arg(long, default_value_t = default_ports().0)]
        port: u16,
        #[arg(long, default_value_t = default_ports().1)]
        http_port: u16,
        #[arg(long, default_value_t = 32)]
        max_players: u16,
        #[arg(long)]
        force: bool,
    },
    /// Run an RP server from `server.json` (defaults to `./server.json`).
    Run {
        #[arg(default_value = "server.json")]
        config: PathBuf,
        /// Disable interactive stdin admin console (for headless launcher child processes).
        #[arg(long)]
        no_stdin: bool,
    },
    /// Scaffold a new modular resource/mod inside an existing server's `resources/` folder.
    CreateResource {
        /// Path to the server directory containing `server.json`.
        server_dir: PathBuf,
        /// Resource name (`[a-zA-Z0-9_-]`, e.g. `police-job`).
        name: String,
        #[arg(long, default_value = "Community")]
        author: String,
    },
    /// Inspect loaded resources and SHA-256 hashes of client mod files.
    ListResources {
        #[arg(default_value = ".")]
        server_dir: PathBuf,
    },
}

fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let cli = Cli::parse();
    match cli.command {
        Command::Init {
            dir,
            name,
            description,
            gamemode,
            port,
            http_port,
            max_players,
            force,
        } => {
            let cfg_path = init_server_dir(
                &dir,
                name,
                description,
                gamemode,
                port,
                http_port,
                max_players,
                force,
            )?;
            println!("[MOONSHINE RP] Created RP server at {}", cfg_path.display());
            println!("  Run with: moonshine-server run \"{}\"", cfg_path.display());
        }
        Command::Run { config, no_stdin } => {
            let cfg = ServerConfig::load(&config)?;
            let server_dir = config
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("."));
            let mut server = RpServer::start(server_dir, cfg)?;
            let console_rx = if no_stdin {
                None
            } else {
                let (tx, rx) = mpsc::channel();
                let _ = std::thread::Builder::new()
                    .name("moonshine-rp-stdin".into())
                    .spawn(move || {
                        let stdin = io::stdin();
                        for line in stdin.lock().lines().map_while(Result::ok) {
                            if tx.send(line).is_err() {
                                break;
                            }
                        }
                    });
                Some(rx)
            };
            server.run_loop(console_rx)?;
        }
        Command::CreateResource {
            server_dir,
            name,
            author,
        } => {
            let res_dir = create_resource_dir(&server_dir, &name, &author)?;
            println!("[MOONSHINE RP] Created resource '{}' at {}", name, res_dir.display());
        }
        Command::ListResources { server_dir } => {
            let cfg_path = server_dir.join("server.json");
            let filter = if cfg_path.is_file() {
                ServerConfig::load(&cfg_path)?.enabled_resources
            } else {
                Vec::new()
            };
            let reg = load_resources(&server_dir, &filter)?;
            println!("Resources ({}):", reg.resources.len());
            for r in &reg.resources {
                println!(
                    "  {} v{} by {} — {} client file(s), {} command(s)",
                    r.manifest.name,
                    r.manifest.version,
                    r.manifest.author,
                    r.summary.client_files.len(),
                    r.summary.commands.len()
                );
                for f in &r.summary.client_files {
                    println!(
                        "    - {} ({} bytes, {:?}, sha256={})",
                        f.rel_path,
                        f.size,
                        f.kind,
                        &f.sha256[..12]
                    );
                }
            }
        }
    }
    Ok(())
}
