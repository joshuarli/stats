use tcp-check as tcp_check

const CHILD = r"""
use tcp-check as tcp_check
cli main(port: Int) {
  print (json.encode(tcp_check.check("127.0.0.1", port)?)?)
}
"""

const ORACLE = r"""
import net from 'node:net';
import {spawn} from 'node:child_process';
const child=process.argv[1];
const tcpCheck = ({host,port}) => new Promise(resolveResult => {
  const socket = net.connect({ host, port, timeout: 10000 });
  const finish = ok => { socket.destroy(); resolveResult({ ok }); };
  socket.once('connect', () => finish(true));
  socket.once('timeout', () => finish(false));
  socket.once('error', () => finish(false));
});
const sockets=new Set();
const ends=[];
let closing=false, accepted=0;
const server=net.createServer(socket=>{ accepted++; sockets.add(socket); ends.push(new Promise(resolve=>socket.once('close',resolve))); socket.on('close',()=>sockets.delete(socket)); socket.resume(); if(closing) socket.destroy(); });
await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
const port=server.address().port;
const xsh=()=>new Promise((resolve,reject)=>{
 const proc=spawn('xsh',[child,'--',String(port)],{stdio:['ignore','pipe','pipe']});
 let stdout='',stderr='';
 proc.stdout.on('data',b=>stdout+=b); proc.stderr.on('data',b=>stderr+=b);
 proc.on('error',reject); proc.on('close',code=>code===0?resolve(JSON.parse(stdout)):reject(new Error(stderr)));
});
try {
 for(const close of [false,true]) {
  closing=close;
  const incumbent=await tcpCheck({host:'127.0.0.1',port});
  const actual=await xsh();
  if(!incumbent.ok || actual.ok!==incumbent.ok) throw new Error('open port mismatch');
 }
 if(accepted!==4) throw new Error(`unexpected connection count ${accepted}`);
 let timer;
 try { await Promise.race([Promise.all(ends),new Promise((_,reject)=>{timer=setTimeout(()=>reject(new Error('connections remain open')),2000);})]); }
 finally { clearTimeout(timer); }
 for(const socket of sockets) socket.destroy();
 await new Promise(resolve=>server.close(resolve));
 const incumbent=await tcpCheck({host:'127.0.0.1',port});
 const actual=await xsh();
 if(incumbent.ok || actual.ok!==incumbent.ok) throw new Error('closed port mismatch');
 console.log('ok');
} finally {
 for(const socket of sockets) socket.destroy();
 if(server.listening) await new Promise(resolve=>server.close(resolve));
}
"""

test loopback_tcp_matches_the_node_observer { |ctx|
  let root = test.temp_dir(ctx, name: "tcp-check")?
  let _ = module.load(p"deploy/observer/tcp-check.xsh")?
  (root / "tcp-check.xsh").write(p"deploy/observer/tcp-check.xsh".read_text()?)
  (root / "child.xsh").write(CHILD)
  let result = run.capture --text --timeout=10s node --input-type=module -e $ORACLE (root / "child.xsh")
  assert result.status.ok, result.stderr
  assert result.stdout.trim() == "ok"
}

test invalid_inputs_fail_closed {
  with listener = net.listen("127.0.0.1", 0)? {
    for host in ["localhost", "127.0.0.2", "127.0.0.1.example", "::1", "127.0.0.1:80", ""] {
      assert !tcp_check.check(host, listener.port, timeout: 100ms)?.ok
    }
    for timeout in [0s, 11s] { assert !tcp_check.check("127.0.0.1", listener.port, timeout:)?.ok }
    assert listener.accept(timeout: 100ms) is Err(_)
  }
  for port in [-1, 0, 65536] { assert !tcp_check.check("127.0.0.1", port, timeout: 100ms)?.ok }
}
