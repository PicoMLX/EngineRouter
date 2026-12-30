//! Launch the actual preparation child and deliberately mismatch the build.
//! Its native Hello reply proves the first frame survived folder resolution.
//! No model is opened and no kernel preparation runs.
#[allow(dead_code)]
#[path = "../enginerouter-magnitude/main.rs"]
mod adapter;
use adapter::{inference, receive_folders};
use magnitude_engine::worker::{
    CHILD_PREFIX, WorkerReport,
    protocol::{EngineBuild, HostMessage, WorkerMessage},
    start_worker_process,
    transport::{MessageReceiver, MessageSender, Transport},
};

fn main() -> std::io::Result<()> {
    magnitude_executor::main("prepare-test", check)
}

fn check() -> std::io::Result<()> {
    receive_folders(true)?;
    let count: usize = std::env::args().nth(1).unwrap().parse().unwrap();
    assert_eq!(CHILD_PREFIX.get().map_or(0, |(n, _)| *n), count);
    let mut command = inference::prepare_command(std::env::args().nth(2).unwrap().into());
    assert!(command.get_envs().any(|(k, v)| k == adapter::FOLDER_COUNT && v.is_none()));
    let marker = command
        .get_envs()
        .find(|(k, _)| *k == adapter::PREPARE_COUNT)
        .and_then(|(_, v)| v)
        .map(|v| v.to_str().unwrap().parse::<usize>().unwrap());
    assert_eq!(marker, (count != 0).then_some(count));
    let worker = start_worker_process(&mut command).expect("spawn preparation worker");
    let (mut incoming, mut outgoing) = worker.transport.split();
    outgoing
        .send(HostMessage::Hello {
            build: EngineBuild("probe".into()),
        })
        .unwrap();
    drop(outgoing);
    let reply = incoming.receive();
    (worker.retire)(WorkerReport::Unreported).unwrap();
    assert!(
        matches!(reply, Ok(Some(WorkerMessage::Hello { build })) if build == EngineBuild::current())
    );
    Ok(())
}
