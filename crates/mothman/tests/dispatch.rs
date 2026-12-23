use mothman::actions::{Action, Target, encode_request};
use serde_json::{Value, json};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};

struct Fixture(PathBuf);

impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let dir = std::env::temp_dir().join(format!(
            "mothman-dispatch-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&dir).unwrap();
        let fixture = Self(dir);
        // ResponseData with an Adept ground weapon of range four.
        fs::write(
            fixture.0.join("data.pb"),
            [
                0x6a, 14, 0x12, 12, 0x08, 0xb7, 2, 0x5a, 7, 8, 1, 0x2d, 0, 0, 0x80, 0x40,
            ],
        )
        .unwrap();
        // ResponseGameInfo with a 16 by 16, all-pathable bit grid.
        let mut map = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        map.extend([0xff; 32]);
        fs::write(fixture.0.join("info.pb"), map).unwrap();
        for tick in [1, 2, 3] {
            fs::write(fixture.0.join(format!("{tick}.pb")), observation(tick)).unwrap();
        }
        fixture
    }

    fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_dispatch"));
        command.arg(&self.0).args(["100", "100", "120"]);
        command
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

fn message(tag: u8, payload: &[u8]) -> Vec<u8> {
    let mut wire = vec![(tag << 3) | 2, u8::try_from(payload.len()).unwrap()];
    assert!(payload.len() < 128);
    wire.extend(payload);
    wire
}

fn observation(tick: u8) -> Vec<u8> {
    let unit = |tag, alliance, owner, kind: &[u8], x: f32| {
        let mut fields = vec![8, 1, 16, alliance, 24, tag, 32];
        fields.extend(kind);
        fields.extend([40, owner]);
        let mut pos = vec![0x0d];
        pos.extend(x.to_le_bytes());
        fields.extend(message(6, &pos));
        fields.push(0x75); // health
        fields.extend(50f32.to_le_bytes());
        message(2, &fields)
    };
    let raw: Vec<_> = [
        unit(1, 1, 2, &[0xb7, 2], 5.0), // Adept
        unit(2, 1, 2, &[84], 5.0),      // Probe
        unit(3, 1, 2, &[84], 5.0),      // Probe
        unit(4, 4, 1, &[49], 2.0),      // Reaper
    ]
    .concat();
    let mut obs = vec![0x48, tick, 0x0a, 2, 8, 2]; // game_loop and player_common.player_id
    obs.extend(message(5, &raw));
    message(10, &message(3, &obs))
}

fn ack(id: u8, results: &[u8]) -> Value {
    let body: Vec<_> = results.iter().flat_map(|&code| [8, code]).collect();
    let mut bytes = message(11, &body);
    bytes.extend([0x88, 6, id]);
    json!({ "response": bytes })
}

fn step() -> Value {
    json!({
        "tick": 1, "tags": [1],
        "orders": [
            { "ability": 16, "units": [2], "point": true, "x": 0, "y": 0, "target": false },
            { "ability": 23, "units": [3], "target": 4 },
            { "ability": 18, "units": [2], "x": 0, "y": 0, "queued": true }
        ]
    })
}

#[test]
fn dispatches_real_protobuf_requests_and_processes_ordered_ack_slots() {
    let fixture = Fixture::new();
    let mut child = fixture
        .command()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let mut call = |input: Value| {
        writeln!(stdin, "{input}").unwrap();
        let mut line = String::new();
        stdout.read_line(&mut line).unwrap();
        serde_json::from_str::<Value>(&line).unwrap()
    };
    let actions = [
        Action::UnitCommand {
            ability: 23,
            target: Target::Unit(4),
            tags: vec![1],
            queue: false,
        },
        Action::UnitCommand {
            ability: 16,
            target: Target::Point { x: 0.0, y: 0.0 },
            tags: vec![2],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::Unit(4),
            tags: vec![3],
            queue: false,
        },
        Action::UnitCommand {
            ability: 18,
            target: Target::None,
            tags: vec![2],
            queue: true,
        },
    ];
    let request = encode_request(&actions, Some(1)).unwrap();
    assert_eq!(call(step()), json!({ "request": request, "count": 4 }));
    assert_eq!(
        call(ack(1, &[1, 3, 1, 1])),
        json!({ "accepted": [true, false, true, true] })
    );
    assert_eq!(
        call(json!({ "tick": 2, "tags": [], "orders": [] })),
        json!({ "request": [], "count": 0 })
    );
    let mut next = step();
    next["tick"] = json!(3);
    let request = encode_request(&actions, Some(3)).unwrap();
    assert_eq!(call(next), json!({ "request": request, "count": 4 }));
    assert_eq!(
        call(ack(3, &[1, 1, 1, 1])),
        json!({ "accepted": [true, true, true, true] })
    );
    drop(stdin);
    assert!(child.wait().unwrap().success());
}

#[test]
fn exits_nonzero_for_missing_or_malformed_acknowledgement() {
    let fixture = Fixture::new();
    for input in [
        None,
        Some(ack(2, &[1; 4])),
        Some(ack(1, &[1; 3])),
        Some(json!({ "response": [255] })),
    ] {
        let mut child = fixture
            .command()
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdin = child.stdin.take().unwrap();
        writeln!(stdin, "{}", step()).unwrap();
        if let Some(input) = input {
            writeln!(stdin, "{input}").unwrap();
        }
        drop(stdin);
        let output = child.wait_with_output().unwrap();
        assert!(!output.status.success());
        assert_eq!(String::from_utf8(output.stdout).unwrap().lines().count(), 1);
        assert!(!output.stderr.is_empty());
    }
}
