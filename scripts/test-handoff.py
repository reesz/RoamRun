"""Isolated admin script and UI checks. Never load a live rule or contact a device."""
from pathlib import Path
import tempfile,runpy,subprocess as sp,os,time,signal,json,shlex
sp.run(['/usr/bin/python3', '-IB', str(Path(__file__).with_name('test-handoff-pairing.py'))], check=True)
m=runpy.run_path(str(Path(__file__).resolve().parents[1]/"Resources/deploy-ios-bridge"))
key='a'*24
rules=m['rules_for']("en0",["192.0.2.77","fe80::f00d","fd00::7"],49152,True)
orig=m['script'](key,rules)
assert '@' not in orig
sp.run(['/bin/sh','-n'],input=orig,text=True,check=True)
shell='/bin/sh -c '+shlex.quote(orig)
s='with timeout of 730 seconds\n if false then\n do shell script '+json.dumps(shell)+' with administrator privileges\n end if\nend timeout\n'
sp.run(['/usr/bin/osascript','-'],input=s,text=True,check=True)
for action in ['stop','timeout','SIGKILL','failed-load']:
 with tempfile.TemporaryDirectory() as d:
  p=Path(d).resolve()
  lease=p/'lease';lease.touch()
  pf=p/'mock-pf'
  pf.write_text('''#!/bin/sh
echo "$@" >> '''+str(p)+'''/calls
case "$*" in
 -sr) echo 'anchor "com.apple/*" all' ;;
 '-s info') echo 'Status: Disabled' ;;
 '-E') echo 'Token : 34567' ;;
 *'-f -') cat > '''+str(p)+'''/lines; touch '''+str(p)+'''/loaded; '''+('exit 1' if action=='failed-load' else 'exit 0')+''' ;;
 *'-sr') if [ -f '''+str(p)+'''/loaded ]; then echo "block mock"; fi ;;
 *'-F rules') unlink '''+str(p)+'''/loaded ;;
esac
''')
  pf.chmod(0o700)
  body=orig.replace('/sbin/pfctl',str(pf)).replace('$(id -u)','0').replace('/private/var/run/deploy-ios-bridge-'+str(os.getuid()),str(p/'run')).replace('/private/tmp/deploy-ios-bridge-$key',str(lease)).replace("600","2" if action=="timeout" else "15")
  assert '/sbin/pfctl' not in body
  proc=sp.Popen(['/bin/sh','-c',body])
  for _ in range(120):
   if (p/'run/active').exists() or proc.poll() is not None:break
   time.sleep(.025)
  if action=='stop':lease.unlink()
  if action=='SIGKILL':proc.kill()
  res=proc.wait(timeout=6)
  if action in ('stop','timeout'):assert res==0,res
  for _ in range(100):
   if not (p/'run').exists():break
   time.sleep(.05)
  calls=(p/'calls').read_text()
  assert (p/'lines').read_text()==rules
  assert not (p/'loaded').exists() and not (p/'run').exists() and '-X 34567' in calls and calls.count('-F rules')==1, calls
  print('verified',action,flush=True)

with tempfile.TemporaryDirectory() as test:
 from unittest.mock import patch
 import io
 root=Path(test)
 g=m['maintain'].__globals__
 class Prompt:
    def __init__(self,*a,**kw):
        self.stdin=io.StringIO();self.returncode=None
        g['RUNTIME'].mkdir(exist_ok=True)
        (g['RUNTIME']/'id').write_text(g['HOLD'].read_text())
        (g['RUNTIME']/'expires').write_text('1000')
        (g['RUNTIME']/'active').touch()
    def poll(self):
        if not (root/'lease').exists():
            (g['RUNTIME']/'id').unlink()
            (g['RUNTIME']/'active').unlink()
            self.returncode=0
        return self.returncode
 calls=[]
 class Clock:
    now=100
    def monotonic(self):return self.now
    def time(self):return self.now
    def sleep(self,seconds):
        self.now+=seconds
        assert self.now<150, 'Simulated handoff stalled'
 def device(p):
    calls.append((g['current']()!=None,g['HOLD'].exists()))
    if len(calls)==3:g['off']()
    return True
 def sample(p):
    return ('ready','Ready for Xcode','cellular' if calls else 'wifi',3,1)
 with patch.dict(g,{'time':Clock(),'sample':sample,'HOLD':root/'hold','RUNTIME':root/'session','lease':lambda key:root/'lease','check_device':device}),patch.object(sp,'Popen',Prompt):
    import contextlib
    buf=io.StringIO()
    with contextlib.redirect_stdout(buf),patch.dict(g,{'GUI':True}):
        g['activate']({},rules,True)
    events=[json.loads(line[len('@handoff '):]) for line in buf.getvalue().splitlines() if line.startswith('@handoff ')]
    assert [entry['phase'] for entry in events[:3]]==['authorizing','bridging','ready'],events
    assert events[1]['links']==0 and 'checked' not in events[1]
    assert events[2]['links']==1 and events[2]['checked']>0 and events[2]['deadline']==1000
    assert [entry['phase'] for entry in events[-3:]]==['restoring','holding','holding'],events
    assert events[-1]['links']==1 and events[-1]['checked']>0
    with patch.dict(g,{'GUI':True, 'OWNER':-1}),patch.object(sp,'Popen',side_effect=AssertionError('Should not ask for admin after owner has quit')):
        g['activate']({},rules,True)
        assert not g['HOLD'].exists() and not (root/'lease').exists()
    assert calls==[(True,True),(True,True),(False,True)],calls
    assert not g['HOLD'].exists() and not (root/'lease').exists()
    print('Simulated early removal and off switch verified.')
