#!/usr/bin/env python3
import json, os, pathlib, subprocess, tempfile, unittest
TOOL = pathlib.Path(__file__).resolve().parents[1] / 'claude-profile'
class Profiles(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
  self.home=pathlib.Path(self.tmp.name);self.reg=self.home/'.config/cockpit/accounts';self.reg.mkdir(parents=True)
  self.beta=self.home/'beta';self.beta.mkdir();(self.reg/'work2.configdir').write_text(str(self.beta))
  self.env=os.environ|{'HOME':str(self.home),'COCKPIT_ACCOUNTS_DIR':str(self.reg)}
 def run_tool(self,*args):return subprocess.run([str(TOOL),*args],env=self.env,text=True,capture_output=True)
 def login(self):(self.beta/'.credentials.json').write_text(json.dumps({'claudeAiOauth':{'accessToken':'fixture-only'}}))
 def test_missing_login_refuses_without_fallback(self):
  r=self.run_tool('--account','work2','env');self.assertNotEqual(r.returncode,0);self.assertNotIn('CLAUDE_CONFIG_DIR=',r.stdout)
 def test_new_beta_and_default_environments(self):
  self.login();r=self.run_tool('--account','work2','env');self.assertEqual(r.returncode,0,r.stderr)
  self.assertIn('CLAUDE_CONFIG_DIR='+str(self.beta),r.stdout);self.assertNotIn('fixture-only',r.stdout)
  r=self.run_tool('env');self.assertIn('CLAUDE_CONFIG_DIR\n',r.stdout);self.assertNotIn('CLAUDE_CONFIG_DIR=',r.stdout)
 def test_legacy_resume_retains_root_and_auth(self):
  p=self.home/'.claude/projects/project/old-session.jsonl';p.parent.mkdir(parents=True);p.write_text('{}\n')
  token=self.reg/'work2.token';token.write_text('fixture-token');token.chmod(0o600)
  r=self.run_tool('--account','work2','--session','old-session','env');self.assertEqual(r.returncode,0,r.stderr)
  self.assertIn('CLAUDE_CONFIG_DIR\n',r.stdout);self.assertIn('CLAUDE_CODE_OAUTH_TOKEN=fixture-token',r.stdout)
 def test_wrong_account_resume_and_duplicate_refused(self):
  self.login();p=self.beta/'projects/project/new-session.jsonl';p.parent.mkdir(parents=True);p.write_text('{}\n')
  self.assertNotEqual(self.run_tool('--session','new-session','env').returncode,0)
  p=self.home/'.claude/projects/project/new-session.jsonl';p.parent.mkdir(parents=True);p.write_text('{}\n')
  self.assertNotEqual(self.run_tool('--account','work2','--session','new-session','env').returncode,0)
 def test_exec_inherits_beta_root_but_clears_token_override(self):
  self.login();bin=self.home/'bin';bin.mkdir();mock=bin/'claude'
  mock.write_text('#!/usr/bin/env python3\nimport os,json\nprint(json.dumps({k:os.getenv(k) for k in ["CLAUDE_CONFIG_DIR","CLAUDE_CODE_OAUTH_TOKEN"]}))\n');mock.chmod(0o755)
  self.env.update(PATH=str(bin)+':'+os.environ['PATH'],CLAUDE_CODE_OAUTH_TOKEN='wrong-account')
  r=self.run_tool('--account','work2','exec','--','-p','fixture');self.assertEqual(r.returncode,0,r.stderr)
  self.assertEqual(json.loads(r.stdout),{'CLAUDE_CONFIG_DIR':str(self.beta),'CLAUDE_CODE_OAUTH_TOKEN':None})
 def test_sync_is_repeatable_and_keeps_credentials_and_transcripts_separate(self):
  source=self.home/'.claude';source.mkdir()
  (source/'settings.json').write_text(json.dumps({'env':{'CLAUDE_CODE_OAUTH_TOKEN':'do-not-copy'},'model':'fixture'}))
  plugins=source/'plugins';plugins.mkdir();content=plugins/'cache/plugin';content.parent.mkdir();content.write_text('fixture');content.chmod(0o444)
  (plugins/'installed_plugins.json').write_text(json.dumps({'installPath':str(content)}))
  memory=source/'projects/project/memory';memory.mkdir(parents=True);(memory/'MEMORY.md').write_text('shared')
  (memory.parent/'old.jsonl').write_text('history')
  self.login()
  (self.home/'.claude.json').write_text(json.dumps({'oauthAccount':{'accountUuid':'alpha'},'projects':{'private':'trust'},'hasCompletedOnboarding':True,'mcpServers':{'fixture':{'type':'http','url':'https://example.invalid/mcp'}}}))
  (self.beta/'.claude.json').write_text(json.dumps({'oauthAccount':{'accountUuid':'beta'},'projects':{'own':'trust'}}))
  for _ in range(2):
   result=self.run_tool('--account','work2','sync');self.assertEqual(result.returncode,0,result.stderr)
  state=json.loads((self.beta/'.claude.json').read_text())
  self.assertEqual(state['oauthAccount']['accountUuid'],'beta')
  self.assertEqual(state['projects'],{'own':'trust'})
  self.assertTrue(state['hasCompletedOnboarding'])
  self.assertIn('fixture',state['mcpServers'])
  self.assertNotIn('CLAUDE_CODE_OAUTH_TOKEN',json.loads((self.beta/'settings.json').read_text())['env'])
  self.assertTrue((self.beta/'projects/project/memory').is_symlink())
  self.assertFalse((self.beta/'projects/project/old.jsonl').exists())
  self.assertEqual(json.loads((self.beta/'plugins/installed_plugins.json').read_text())['installPath'],str(self.beta/'plugins/cache/plugin'))
  self.assertEqual(json.loads((self.beta/'.credentials.json').read_text())['claudeAiOauth']['accessToken'],'fixture-only')
 def beta_session(self,sid):
  files=[f'projects/project/{sid}.jsonl',f'projects/project/{sid}/subagents/agent-1.jsonl',f'file-history/{sid}/edit@v1',
         f'session-env/{sid}/hook.sh',f'uploads/{sid}/image.jpg',f'teams/session-{sid[:8]}/config.json']
  for rel in files:(self.beta/rel).parent.mkdir(parents=True,exist_ok=True);(self.beta/rel).write_text(rel)
  (self.beta/f'tasks/session-{sid[:8]}').mkdir(parents=True)
  return files+[f'tasks/session-{sid[:8]}']
 def test_move_carries_the_session_between_roots(self):
  self.login();sid='abcdef12-move';files=self.beta_session(sid);alpha=self.home/'.claude'
  self.assertNotEqual(self.run_tool('--session',sid,'env').returncode,0)
  r=self.run_tool('--session',sid,'--move','env');self.assertEqual(r.returncode,0,r.stderr);self.assertIn('CLAUDE_CONFIG_DIR\n',r.stdout)
  r=self.run_tool('--session',sid,'--wait','0','move');self.assertEqual(r.returncode,0,r.stderr)
  for rel in files:self.assertTrue((alpha/rel).exists(),rel);self.assertFalse((self.beta/rel).exists(),rel)
  self.assertEqual((alpha/files[0]).read_text(),files[0])
  r=self.run_tool('--session',sid,'env');self.assertEqual(r.returncode,0,r.stderr)
  self.assertEqual(self.run_tool('--session',sid,'move').returncode,0)
  memory=alpha/'projects/project/memory';memory.mkdir()
  r=self.run_tool('--account','work2','--session',sid,'move');self.assertEqual(r.returncode,0,r.stderr)
  for rel in files:self.assertTrue((self.beta/rel).exists(),rel);self.assertFalse((alpha/rel).exists(),rel)
  self.assertEqual((self.beta/'projects/project/memory').resolve(),memory)
  r=self.run_tool('--account','work2','--session',sid,'env');self.assertIn('CLAUDE_CONFIG_DIR='+str(self.beta),r.stdout)
 def test_move_refuses_an_open_session_or_a_clash_and_moves_nothing(self):
  self.login();sid='fedcba98-open';files=self.beta_session(sid);alpha=self.home/'.claude'
  holder=subprocess.Popen(['sleep','30']);self.addCleanup(holder.kill)
  start=pathlib.Path(f'/proc/{holder.pid}/stat').read_text().rsplit(')',1)[1].split()[19]
  (self.beta/'sessions').mkdir();(self.beta/f'sessions/{holder.pid}.json').write_text(json.dumps({'pid':holder.pid,'sessionId':sid,'procStart':start}))
  r=self.run_tool('--session',sid,'--wait','0.3','move');self.assertNotEqual(r.returncode,0);self.assertIn('still open',r.stderr)
  holder.kill();holder.wait()
  clash=alpha/f'file-history/{sid}';clash.mkdir(parents=True)
  r=self.run_tool('--session',sid,'--wait','0','move');self.assertNotEqual(r.returncode,0);self.assertIn(str(clash),r.stderr)
  for rel in files:self.assertTrue((self.beta/rel).exists(),rel)
  clash.rmdir()
  r=self.run_tool('--session',sid,'--wait','0','move');self.assertEqual(r.returncode,0,r.stderr)
  for rel in files:self.assertTrue((alpha/rel).exists(),rel)
if __name__=='__main__':unittest.main()
