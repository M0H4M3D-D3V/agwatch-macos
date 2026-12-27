// Runs lib/menubar.js against fake Cocoa objects: logic only, not real macOS.
// Run: node test/menubar_logic.js
const fs=require('fs'),vm=require('vm');let clock=1e12,ticks=0,log=[],titleCb=null,webTitle='agwatch',waits=[],shown=false,running=false;
const files={'title.txt':clock/1000-10+'\nAN 5%\n'+(clock/1000-1)+'\n1.0.0\nAnthropic: 5 hour 5%\n','interval':''};
const nil={isNil:()=>true}, str=s=>({isNil:()=>false,js:s});
const button={window:{windowNumber:'7'},bounds:{},setButtonType(){},get state(){return String(this.s||0)},set state(v){this.s=v}};
const events=[{type:'1',windowNumber:'7'},null,'t:cmd:1:refresh',null,null,'done',null,'t:cmd:2:interval 1800',null,'t:cmd:3:interval 60',null,'end','new',null,'t:cmd:8:interval 0',null,'end','t:cmd:4:theme dark',null,'press','end','new',null,()=>{waits.length=0},null,()=>log.push('sleeps '+Math.max(...waits)+' s, title'+button.title),{type:'1',windowNumber:'7'},null,{type:'1',windowNumber:'7',selfClose:1},null,{type:1,windowNumber:9},'t:cmd:5:menubar icon',null,()=>log.push('title='+button.title+' tip='+button.toolTip),'t:cmd:6:menubar text',null,'t:cmd:7:quit',null];
const app={setActivationPolicy(){},finishLaunching:0,activateIgnoringOtherApps(){},sendEvent(e){log.push('send '+e.windowNumber)},
 nextEventMatchingMaskUntilDateInModeDequeue(){ if(++ticks>60) throw 'never quit'; clock+=300; let e=events.shift(); if(e===undefined) throw 'ran out';
  if(typeof e==='function'){e();e=null}else if(e==='done'){running=false;files['title.txt']=clock/1000+'\nAN 6%\n'+(clock/1000+300)+'\n1.0.0\nAnthropic: 5 hour 6%\nOpenAI: Offline\n';webTitle='agwatch';e=null} else if(e==='end'){running=false;e=null} else if(e==='new'){files['title.txt']=clock/1000+'\nAN 6%\n'+(clock/1000+300)+'\n1.0.0\nAnthropic: 5 hour 6%\nOpenAI: Offline\n';e=null} else if(e==='press'){button.state=1;e=null} else if(typeof e==='string'){webTitle=e.slice(2);e=null}
  if(e&&e.selfClose)shown=false;
  return e?Object.assign({isNil:()=>false},e):nil}};
const $=x=>({js:x,writeToFileAtomicallyEncodingError(p){files[p.split('/').pop()]=x;log.push(p.split('/').pop()+'='+x)}});
Object.assign($,{NSApplication:{sharedApplication:app},NSStatusBar:{systemStatusBar:{statusItemWithLength:()=>({button}),removeStatusItem(){log.push('removed')}}},
 NSString:{stringWithContentsOfFileEncodingError:p=>str(files[p.split('/').pop()]||'')},NSImage:{alloc:{initWithContentsOfFile:()=>({isNil:()=>false,setTemplate(){}})},imageWithSystemSymbolNameAccessibilityDescription:()=>nil},NSMakeRect(){},NSMakeSize(){},
 WKWebViewConfiguration:{alloc:{init:{}}},WKWebsiteDataStore:{nonPersistentDataStore:1},WKWebView:{alloc:{initWithFrameConfiguration:()=>({get title(){return str(webTitle)},loadFileURLAllowingReadAccessToURL(){log.push('load')}})}},
 NSViewController:{alloc:{init:{}}},NSPopover:{alloc:{init:{get isShown(){return shown},performClose(){shown=false;log.push('close')},showRelativeToRectOfViewPreferredEdge(){shown=true;log.push('open')}}}},
 NSURL:{fileURLWithPath:()=>1,fileURLWithPathIsDirectory:()=>1},NSDate:{dateWithTimeIntervalSinceNow:(x)=>{waits.push(x);return 1}},
 NSTask:{alloc:{get init(){return {get isRunning(){return running},get launch(){running=true;log.push('launch '+this.arguments.js.join(' '))}}}}},exit(c){log.push('exit '+c);throw 'exit'}});
class D extends Date{static now(){return clock}}
const ctx=vm.createContext({ObjC:{import(){}},$,Date:D}); vm.runInContext(fs.readFileSync(__dirname+'/../lib/menubar.js','utf8'),ctx);
try{ctx.run(['/s','/x.sh'])}catch(e){if(e!=='exit')log.push('ERR '+e)} 
const want='load, open, launch /x.sh collect, load, interval=1800, launch /x.sh collect --keep, load, interval=0, launch /x.sh collect --keep, theme=dark, launch /x.sh collect --keep, close, sleeps 60 s, title AN 6%, load, open, close, send 9, menubar=icon, launch /x.sh collect --keep, title= tip=Anthropic: 5 hour 6%\nOpenAI: Offline, menubar=text, removed, exit 0';
const got=log.join(', ');console.log(got===want&&button.title===' AN 6%'?'ok   menu bar logic':'FAIL\n got  '+got+'\n want '+want);process.exit(got===want?0:1);
