// ignore_for_file: avoid_relative_lib_imports, avoid_print
// 流量暴涨回归检查：共享字节预算、范围完整性、取消失停、令牌桶、拒绝 200 与失败回退。
// 纯 dart:io，本机可直接运行：dart tool/cdn_traffic_check.dart
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import '../lib/utils/cdn_accelerator.dart';
import '../lib/utils/download_budget.dart';

int patternByte(int i) => ((i * 31) ^ (i >> 8) ^ 0x5a) & 0xff;
Uint8List pattern(int start, int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) out[i] = patternByte(start + i);
  return out;
}
void check(bool ok, String message) { if (!ok) throw StateError('FAIL: '+message); }

class Source {
  late HttpServer server;
  int sent=0, requests=0, active=0, maxActive=0, writeErrors=0;
  Source(this.size, {this.oversize=false, this.ignoreRange=false, this.failStart, this.failures=0, this.chunk=16384, this.delayMicros=0});
  final int size, chunk, delayMicros; final bool oversize,ignoreRange; final int? failStart; int failures;
  Future<void> start() async {
    server=await HttpServer.bind(InternetAddress.loopbackIPv4,0);
    server.listen((r){unawaited(handle(r));});
  }
  Future<void> handle(HttpRequest r) async {
    requests++; active++; if(active>maxActive)maxActive=active;
    final response=r.response;
    var start=0; var requestedEnd=size-1;
    final raw=r.headers.value('range');
    if(raw!=null && raw.startsWith('bytes=')){ final p=raw.substring(6).split('-'); start=int.parse(p[0]); if(p.length>1&&p[1].isNotEmpty)requestedEnd=min(size-1,int.parse(p[1])); }
    var count=0;
    try {
      if(!ignoreRange && failStart==start && failures>0){failures--; r.response.statusCode=500; await response.close(); return;}
      if(ignoreRange){response.statusCode=200;response.contentLength=size-start;}
      else {response.statusCode=206; final end=min(size-1,requestedEnd); response.headers.set('content-range','bytes $start-$end/$size'); response.contentLength=end-start+1;}
      var pos=start; final limit=size;
      while(pos<limit){
        final length=min(chunk,limit-pos);
        response.add(pattern(pos,length)); await response.flush(); count+=length; sent+=length; pos+=length; if(delayMicros>0)await Future<void>.delayed(Duration(microseconds:delayMicros));
        if(!ignoreRange && !oversize && pos>requestedEnd)break;
        if(raw!=null && !oversize && !ignoreRange && pos>requestedEnd)break;
      }
      await response.close();
    } catch(_) { writeErrors++; } finally { active--; }
  }
}

Future<void> fetch(String url,{bool collect=true, int stopAfter=0, int? durationMs}) async {
  final c=HttpClient()..autoUncompress=false; HttpClientRequest? req;
  final result=<String,Object?>{}; int received=0; List<int>? bytes;
  try {
    req=await c.getUrl(Uri.parse(url)); final resp=await req.close();
    result['status']=resp.statusCode; final builder=collect?BytesBuilder(copy:false):null;
    final done=Completer<void>();
    Timer? timer;
    late StreamSubscription<List<int>> sub;
    sub=resp.listen((d){received+=d.length; builder?.add(d); if(stopAfter>0&&received>=stopAfter){unawaited(sub.cancel()); if(!done.isCompleted)done.complete();}},onDone:(){if(!done.isCompleted)done.complete();},onError:(Object e){if(!done.isCompleted)done.completeError(e);},cancelOnError:true);
    if(durationMs!=null) timer=Timer(Duration(milliseconds:durationMs),(){unawaited(sub.cancel());if(!done.isCompleted)done.complete();});
    await done.future; timer?.cancel();
    if(builder!=null){bytes=builder.takeBytes();}
    result['bytes']=received; if(bytes!=null)result['body']=bytes;
  } finally { c.close(force:true); }
  _last=result;
}
late Map<String,Object?> _last;
Map<String,Object?> get last => _last;

Future<void> main() async {
  final budget=DownloadBudget(100); check(budget.consume(60),'first reservation'); check(!budget.consume(50),'overrun rejected'); check(budget.usedBytes==100,'hard cap accounted'); check(!budget.consume(40),'exhausted rejects more'); check(budget.exhausted,'exhaustion visible'); print('PASS budget: max=100 used=${budget.usedBytes}');
  // 正常分片：每字节都按顺序还原，无多请求。
  { final src=Source(1100123); await src.start(); final acc=CdnAccelerator(connections:3,chunkSize:65536,rateBytesPerSecond:200*1024*1024,burstBytes:64*1024*1024); check(await acc.start(),'start');
    final u=acc.rewrite('http://127.0.0.1:${src.server.port}/video'); await fetch(u); await Future<void>.delayed(const Duration(milliseconds:80));
    final body=last['body']! as Uint8List; check(last['status']==206,'split status'); check(body.length==src.size,'full length'); for(var i=0;i<body.length;i++){if(body[i]!=patternByte(i))throw StateError('byte mismatch $i');} check(src.sent>=src.size && src.sent<=src.size+64*1024,'no over-read: sent=${src.sent}'); print('PASS split integrity: size=${src.size} received=${body.length} upstreamSent=${src.sent} requests=${src.requests} peakConn=${src.maxActive}'); await acc.stop(); await src.server.close(force:true); }
  // 下游只取消，不再排空上游；共享令牌桶把在途流量压在预算附近。
  { final src=Source(32*1024*1024,chunk:32768); await src.start(); final acc=CdnAccelerator(connections:4,chunkSize:65536,rateBytesPerSecond:256*1024,burstBytes:128*1024); check(await acc.start(),'start'); final u=acc.rewrite('http://127.0.0.1:${src.server.port}/big');
    await fetch(u,collect:false,stopAfter:96*1024); await Future<void>.delayed(const Duration(milliseconds:700));
    check(src.sent<4*1024*1024,'cancel must stop upstream, got ${src.sent}'); check((last['bytes']! as int)<1024*1024,'downstream bounded'); print('PASS cancel: received=${last['bytes']} upstreamSent=${src.sent} of ${src.size} requests=${src.requests}'); await acc.stop(); await src.server.close(force:true); }
  // 持续读取一秒：令牌桶限速。
  { final src=Source(16*1024*1024,chunk:32768); await src.start(); final acc=CdnAccelerator(connections:4,chunkSize:65536,rateBytesPerSecond:256*1024,burstBytes:128*1024); check(await acc.start(),'start'); final u=acc.rewrite('http://127.0.0.1:${src.server.port}/rate');
    final sw=Stopwatch()..start(); await fetch(u,collect:false,durationMs:1200); sw.stop(); final got=last['bytes']! as int; final allowed=128*1024+256*1024*(sw.elapsedMilliseconds/1000)+160*1024; check(got<=allowed,'rate exceeded got=$got allowed=$allowed'); await Future<void>.delayed(const Duration(milliseconds:150)); print('PASS pacing: elapsedMs=${sw.elapsedMilliseconds} received=$got allowed=$allowed upstreamSent=${src.sent}'); await acc.stop(); await src.server.close(force:true); }
  // 不支持 Range 的 200 整文件响应必须拒绝，不得当作正文转发。
  { final src=Source(128*1024*1024,ignoreRange:true,chunk:32768,delayMicros:2000); await src.start(); final acc=CdnAccelerator(connections:4,chunkSize:65536,rateBytesPerSecond:100*1024*1024,burstBytes:64*1024*1024); check(await acc.start(),'start'); final u=acc.rewrite('http://127.0.0.1:${src.server.port}/norange');
    await fetch(u,collect:true); await Future<void>.delayed(const Duration(milliseconds:150)); check(last['status']==502,'norange rejected status=${last['status']}'); check(last['bytes']==0,'no body forwarded'); check(src.sent<16*1024*1024,'upstream stopped early sent=${src.sent}'); print('PASS reject status200: status=${last['status']} body=${last['bytes']} upstreamSent=${src.sent} of ${src.size}'); await acc.stop(); await src.server.close(force:true); }
  // 分片连续失败后，单连接从下游未写出的位置补齐，字节完整。
  { const total=384*1024; final src=Source(total,failStart:65536,failures:3,chunk:16384); await src.start(); final acc=CdnAccelerator(connections:3,chunkSize:65536,rateBytesPerSecond:200*1024*1024,burstBytes:64*1024*1024); check(await acc.start(),'start'); final u=acc.rewrite('http://127.0.0.1:${src.server.port}/fallback');
    await fetch(u); final body=last['body']! as Uint8List; check(last['status']==206,'fallback status'); check(body.length==total,'fallback length=${body.length}'); for(var i=0;i<total;i++){if(body[i]!=patternByte(i))throw StateError('fallback mismatch $i');} print('PASS fallback integrity: size=$total received=${body.length} upstreamSent=${src.sent} extra=${src.sent-total} requests=${src.requests}'); await acc.stop(); await src.server.close(force:true); }
  // 生产默认参数：8 路、1MiB 分片、4MiB/s 持续 + 8MiB 突发；总时长须受令牌桶约束。
  {
    const total=24*1024*1024; final src=Source(total,chunk:65536); await src.start();
    final acc=CdnAccelerator();
    check(acc.connections==8&&acc.chunkSize==1024*1024,'default split config');
    check(acc.rateBytesPerSecond==4*1024*1024&&acc.burstBytes==8*1024*1024,'default cap config');
    check(await acc.start(),'start'); final u=acc.rewrite('http://127.0.0.1:${src.server.port}/production');
    final sw=Stopwatch()..start(); await fetch(u); sw.stop(); final got=last['bytes']! as int;
    final allowed=8*1024*1024+4*1024*1024*(sw.elapsedMilliseconds/1000);
    check(last['status']==206&&got==total,'production full response status=${last['status']} bytes=$got');
    check(got<=allowed,'production cap exceeded got=$got allowed=$allowed');
    final mbPerMin=(got/sw.elapsedMilliseconds)*60000/1048576;
    print('PASS production defaults: bytes=$got elapsedMs=${sw.elapsedMilliseconds} effectiveMiBperMin=${mbPerMin.toStringAsFixed(1)} peakConn=${src.maxActive} upstreamSent=${src.sent}');
    await acc.stop(); await src.server.close(force:true);
  }
  print('ALL PASS');
  exit(0);
}
