///|
#borrow(path)
extern "C" fn open_serial(
  path : Bytes,
  baud : Int32,
  bits : Int32,
  stops : Int32,
  parity : Int32,
  flow : Int32,
) -> Int64 = "msc_open"

///|
#borrow(buf)
extern "C" fn transfer(
  fd : Int64,
  buf : Bytes,
  offset : Int32,
  len : Int32,
  send : Int32,
) -> Int32 = "msc_io"

///|
extern "C" fn close_serial(fd : Int64) -> Unit = "msc_close"

///|
priv struct Playback {
  entries : Array[@scpi.Exchange]
  mut index : Int32
  mut pending : Bytes?
}

///|
priv enum Wire {
  Script(Playback)
  Stream(@socket.Tcp)
  Serial(Int64)
}

///|
fn Wire::close(self : Wire) -> Unit {
  match self {
    Script(_) => ()
    Stream(s) => s.close()
    Serial(fd) => close_serial(fd)
  }
}

///|
async fn Wire::write(self : Wire, buf : Bytes) -> Unit {
  match self {
    Script(p) => {
      guard p.entries.get(p.index) is Some(e) &&
        buf == @utf8.encode((e.request.query + "\n")[:]) else {
        raise @scpi.FrameError("offline query mismatch")
      }
      p.pending = Some(e.bytes)
      p.index += 1
    }
    Stream(s) => s.write(buf)
    Serial(fd) => {
      let mut i = 0
      while i < buf.length() {
        let n = transfer(fd, buf, i, buf.length() - i, 1)
        guard n >= 0 else { raise @scpi.FrameError("serial write failed") }
        if n == 0 {
          @aio.sleep(1)
        }
        i += n
      }
    }
  }
}

///|
async fn Wire::read(self : Wire) -> Bytes? {
  match self {
    Script(p) => {
      let chunk = p.pending
      p.pending = None
      chunk
    }
    Stream(s) => s.read_some(max_len=4096)
    Serial(fd) => {
      let buf = Bytes::make(4096, 0)
      while true {
        let n = transfer(fd, buf, 0, 4096, 0)
        if n < 0 {
          return None
        }
        if n > 0 {
          return Some(buf[:n].to_owned())
        }
        @aio.sleep(1)
      }
      None
    }
  }
}

///|
async fn connect_wire(ep : @scpi.Endpoint) -> Wire {
  if ep.script is Some(trace) {
    return Script({ entries: trace.exchanges, index: 0, pending: None, })
  }
  if ep.transport == "serial" {
    for i = 0; ; i = i + 1 {
      let fd = open_serial(
        @utf8.encode((ep.host + "\u0000")[:]),
        ep.baud,
        ep.bits,
        ep.stops,
        ep.parity,
        ep.flow,
      )
      if fd < 0L && ep.host.has_prefix("pipe\\moonscpi-") && i < 20 {
        @aio.sleep(1)
        continue
      }
      guard fd >= 0L else {
        raise @scpi.FrameError("serial open failed or port busy: " + ep.host)
      }
      return Serial(fd)
    }
  }
  let wire = Wire::Stream(
    @socket.Tcp::connect_to_host(ep.host[:], port=ep.port),
  )
  if ep.transport == "visa" {
    let mut ready = false
    defer (if !ready { wire.close() })
    wire.write(@utf8.encode(("OPEN " + ep.resource + "\n")[:]))
    let decoder = @scpi.Decoder::new(Text)
    while wire.read() is Some(chunk) {
      if decoder.feed(chunk[:]) is Some(reply) {
        if reply is Line("OK") {
          ready = true
        }
        break
      }
    }
    guard ready else { raise @scpi.FrameError("VISA resource rejected") }
  }
  wire
}
