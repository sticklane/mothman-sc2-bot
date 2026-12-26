//! Blocking local SC2 connection. Every request has exactly one binary reply.
use std::{
    error::Error,
    io::{Read, Write},
    net::{Ipv4Addr, TcpStream},
    time::{Duration, Instant},
};
use tungstenite::{Message, WebSocket, client::client_with_config, protocol::WebSocketConfig};

type Result<T> = std::result::Result<T, Box<dyn Error>>;
const LIMIT: usize = 128 << 20;
const TIMEOUT: Duration = Duration::from_secs(20);

pub struct Client {
    socket: WebSocket<TcpStream>,
}

impl Client {
    /// Allow the local SC2 process time to bind its loopback socket.
    pub fn connect(port: u16) -> Result<Self> {
        let addr = (Ipv4Addr::LOCALHOST, port);
        let deadline = Instant::now() + TIMEOUT;
        let stream = loop {
            match TcpStream::connect_timeout(&addr.into(), Duration::from_secs(1)) {
                Ok(stream) => break stream,
                Err(e)
                    if e.kind() == std::io::ErrorKind::ConnectionRefused
                        && Instant::now() < deadline =>
                {
                    std::thread::sleep(Duration::from_millis(200))
                }
                Err(e) => return Err(e.into()),
            }
        };
        stream.set_nodelay(true)?;
        stream.set_read_timeout(Some(TIMEOUT))?;
        stream.set_write_timeout(Some(TIMEOUT))?;
        let config = WebSocketConfig::default()
            .max_message_size(Some(LIMIT))
            .max_frame_size(Some(LIMIT));
        let (socket, _) = client_with_config(
            format!("ws://127.0.0.1:{port}/sc2api"),
            stream,
            Some(config),
        )?;
        Ok(Self { socket })
    }

    pub fn exchange(&mut self, request: Vec<u8>) -> Result<Vec<u8>> {
        exchange(&mut self.socket, request)
    }

    pub fn close(mut self) -> Result<()> {
        self.socket.close(None)?;
        Ok(())
    }
}

fn exchange<S: Read + Write>(socket: &mut WebSocket<S>, request: Vec<u8>) -> Result<Vec<u8>> {
    if request.is_empty() || request.len() > LIMIT {
        return Err("invalid SC2 request size".into());
    }
    socket
        .send(Message::Binary(request.into()))
        .map_err(|e| format!("sending request: {e}"))?;
    loop {
        match socket.read().map_err(|e| format!("reading reply: {e}"))? {
            Message::Binary(bytes) if !bytes.is_empty() => return Ok(bytes.to_vec()),
            Message::Ping(_) | Message::Pong(_) => continue,
            _ => return Err("expected a binary SC2 response".into()),
        }
    }
}

/// Framing used by the drill harness only. EOF is valid between requests.
pub fn serve(
    mut input: impl Read,
    mut out: impl Write,
    mut call: impl FnMut(Vec<u8>) -> Result<Vec<u8>>,
) -> Result<()> {
    let mut header = [0; 4];
    while input.read(&mut header[..1])? != 0 {
        input.read_exact(&mut header[1..])?;
        let len = u32::from_be_bytes(header) as usize;
        if !(1..=LIMIT).contains(&len) {
            return Err("invalid SC2 frame size".into());
        }
        let mut request = vec![0; len];
        input.read_exact(&mut request)?;
        let reply = call(request)?;
        out.write_all(&u32::try_from(reply.len())?.to_be_bytes())?;
        out.write_all(&reply)?;
        out.flush()?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{self, Cursor};
    use tungstenite::protocol::Role;

    struct Mock(Cursor<Vec<u8>>, Vec<u8>);
    impl Read for Mock {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            self.0.read(buf)
        }
    }
    impl Write for Mock {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            self.1.write(buf)
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    fn mock(bytes: &[u8]) -> WebSocket<Mock> {
        WebSocket::from_raw_socket(
            Mock(Cursor::new(bytes.to_vec()), vec![]),
            Role::Client,
            None,
        )
    }
    #[test]
    fn two_calls_with_ping_and_fragmented_reply() {
        let mut socket = mock(&[0x89, 1, 4, 0x02, 1, 5, 0x80, 1, 6, 0x82, 1, 7]);
        let mut out = vec![];
        serve(&[0, 0, 0, 1, 1, 0, 0, 0, 1, 2][..], &mut out, |request| {
            exchange(&mut socket, request)
        })
        .unwrap();
        assert_eq!(out, [0, 0, 0, 2, 5, 6, 0, 0, 0, 1, 7]);
    }
    #[test]
    fn fail_on_truncation_empty_frame_oversize_and_nonbinary() {
        for data in [&[0u8][..], &[0, 0, 0, 2, 1], &[0; 4], &[255; 4]] {
            assert!(serve(data, vec![], |_| panic!()).is_err());
        }
        for data in [&[0x81, 1, 65][..], &[0x88, 0], &[0x82, 0]] {
            assert!(exchange(&mut mock(data), vec![1]).is_err());
        }
    }
}

pub mod game;
