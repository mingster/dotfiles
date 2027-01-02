#!/usr/bin/env bash
# shellcheck source=lib/asdf-pin.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/asdf-pin.sh"
# Real fixture commits and worktrees; only the forge is faked.
set -euo pipefail
python3 - "$(cd "$(dirname "$0")/.." && pwd)/head-checks.sh" <<'PY'
import hashlib, json, os, pathlib, select, subprocess, sys, tempfile, time
runner=sys.argv[1]
passed=failed=0
with tempfile.TemporaryDirectory() as temp:
    root=pathlib.Path(temp); repo=root/'fixture'; repo.mkdir(); binpath=root/'bin'; binpath.mkdir()
    gh=binpath/'gh'
    reader=binpath/'reader'
    reader.write_text('#!/usr/bin/env bash\ncase "$1" in hardware) echo "12 8 1000000000";; model) echo fixture;; *) echo "0 90";; esac\n'); reader.chmod(0o755)
    gh.write_text('''#!/usr/bin/env python3
import json,os,sys,pathlib
if sys.argv[2]=='view': print(json.dumps({'headRefOid':os.environ['GH_HEAD'],'baseRefOid':os.environ['GH_BASE']}))
elif sys.argv[2]=='comment': pathlib.Path(os.environ['COMMENTS']).write_text(pathlib.Path(sys.argv[sys.argv.index('--body-file')+1]).read_text())
else: sys.exit(1)
'''); gh.chmod(0o755)
    def git(*args):
        return subprocess.check_output(['git','-C',str(repo),*args],text=True,stderr=subprocess.DEVNULL).strip()
    git('init','-q'); git('config','user.name','Fixture'); git('config','user.email','fixture@example.invalid')
    (repo/'code.txt').write_text('base\n'); git('add','.'); git('commit','-qm','base'); base=git('rev-parse','HEAD'); git('update-ref','refs/remotes/origin/main',base)
    (repo/'.agents').mkdir(); conf=repo/'.agents/head-checks.conf'; order=root/'order'; comments=root/'comments'
    env=dict(os.environ,PATH=str(binpath)+os.pathsep+os.environ['PATH'],HOME=str(root/'home'),GH_BASE=base,COMMENTS=str(comments),ORCA_TEST_SECRET='SECRET_MUST_NOT_APPEAR',HEAVY_GATE_READER=str(reader),HEAVY_GATE_POLL_SECONDS='0.02',HEAD_CHECKS_WAIT_SECONDS='0')
    env.pop('HEAD_CHECKS_SLOTS',None)
    def run(name,commands,expected,pr=True,override=False):
        global passed,failed
        conf.write_text(commands+'\n'); (repo/'code.txt').write_text(name+'\n'); git('add','.'); git('commit','-qm',name); head=git('rev-parse','HEAD'); env['GH_HEAD']=head
        order.unlink(missing_ok=True); comments.unlink(missing_ok=True)
        (repo/'.env.local').write_text('secret=SECRET_MUST_NOT_APPEAR\n')
        result=subprocess.run(['bash',runner,'--repo',str(repo),*(['--pr','7'] if pr else ['--ref',head]),*(['--config',str(conf)] if override else [])],env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
        receipt=comments.read_text() if comments.exists() else ''
        good=(result.returncode==expected and ('Checks: '+('PASS' if expected==0 else 'FAIL')+' head='+head in receipt if pr else not comments.exists()) and 'SECRET_MUST_NOT_APPEAR' not in result.stdout+receipt and not (root/'home/orca/workspaces/fixture/_checks.lock').exists())
        if good: passed+=1; print('ok  ',name)
        else: failed+=1; print('FAIL',name,result.returncode,result.stdout,receipt)
        return result,head
    line=lambda text: "printf '%s\\n' '"+text+"' >> '"+str(order)+"'"
    run('ordered exact head checks',line('lint')+'\n'+line('typecheck')+'\n'+line('tests')+'\n'+'test ! -f .env.local\ntest "$(git rev-parse HEAD)" = "$HEAD_CHECK_SHA"\nprintf "%s" "${ORCA_TEST_SECRET:-}"',0)
    if order.read_text()=='lint\ntypecheck\ntests\n': passed+=1; print('ok   cheapest first order')
    else: failed+=1; print('FAIL order')
    # Checklist helpers follow the remote dotfiles checkout, including paths with spaces.
    helper='python3 "${DOTFILES_DIR:-$HOME/dotfiles}/script/check-path.py"'
    custom=root/'remote dotfiles'
    (custom/'script').mkdir(parents=True)
    (custom/'script/check-path.py').write_text('print("custom dotfiles helper")\n')
    env['DOTFILES_DIR']=str(custom)
    run('checklist receives DOTFILES_DIR',helper,0)
    env.pop('DOTFILES_DIR')
    default=root/'home/dotfiles/script'
    default.mkdir(parents=True)
    (default/'check-path.py').write_text('print("default dotfiles helper")\n')
    run('checklist defaults to home dotfiles',helper,0)
    # The fetched PR base can be ahead of stale origin/main and diverge from HEAD.
    fresh=git('commit-tree',git('rev-parse',env['GH_HEAD']+'^{tree}'),'-p',env['GH_HEAD'],'-m','fresh PR base')
    env['GH_BASE']=fresh
    expected=env['GH_HEAD']
    run('checklist receives actual PR merge base', 'test "$HEAD_CHECK_BASE" = "'+expected+'"',0)
    env['GH_BASE']=base
    # An asdf shim exits 126 when its HOME has no .tool-versions; a step that sets its own HOME must still get the real python3.
    shims=root/'home/.asdf/shims'; shims.mkdir(parents=True); realbin=root/'real-python'; realbin.mkdir()
    (realbin/'python3').symlink_to(sys.executable)
    (shims/'python3').write_text('#!/usr/bin/env bash\n[ -f "$HOME/.tool-versions" ] || { echo "asdf: no version set for python" >&2; exit 126; }\nexec "'+str(realbin/'python3')+'" "$@"\n'); (shims/'python3').chmod(0o755)
    (binpath/'asdf').write_text('#!/usr/bin/env bash\n[ "$1 $2" = "which python3" ] && echo "'+str(realbin/'python3')+'"\n'); (binpath/'asdf').chmod(0o755)
    (root/'home/.tool-versions').write_text('python 3.0.0\n')
    run('step python3 survives a test-owned HOME',"HOME=$(mktemp -d) python3 -c 'print(1)'",0)
    (binpath/'asdf').unlink(); (root/'home/.tool-versions').unlink()
    import shutil; shutil.rmtree(root/'home/.asdf')
    # A huge log yields a receipt at or under the cap that names the full log file.
    env['HEAD_CHECKS_LOG_DIR']=str(root/'logs'); (root/'logs').mkdir(exist_ok=True)
    big,big_head=run('large log receipt is bounded',"head -c 200000 /dev/zero | tr '\\0' x; echo",0)
    text=comments.read_text()
    full=root/'logs'/('head-checks-'+big_head[:12]+'.log')
    if len(text)<=20000 and ('Full log: '+str(full)) in text and full.exists() and len(full.read_text())>200000 and text.startswith('Checks: PASS head='+big_head):
        passed+=1; print('ok   receipt is capped and names the full log')
    else: failed+=1; print('FAIL bounded receipt',len(text),full.exists())
    run('stop at first red',line('lint')+'\nexit 9\n'+line('tests'),1)
    if order.read_text()=='lint\n': passed+=1; print('ok   later checks never start')
    else: failed+=1; print('FAIL later checks ran')
    # #1633: BSD sed dies with "illegal byte sequence" on bytes its locale cannot read; the log seds must not.
    for loc in ('C','en_US.UTF-8'):
        env['LC_ALL']=loc
        run('step output with non-UTF-8 bytes passes under LC_ALL='+loc,"printf '\\377\\376 \\344\\270\\255\\n'; printf 'UNCHECKED: x y\\n'",0)
    env.pop('LC_ALL')
    run('a real failing step still fails with non-ASCII output',"printf '\\377\\n'; exit 3",1)
    # A killed check (exit 137) still blocks, but says the code was not judged.
    run('kill signal check',line('before')+'\nkill -9 $$\n'+line('after'),1)
    receipt=comments.read_text(); result_line=[l for l in receipt.splitlines() if l.startswith('Result: ')][-1]
    if receipt.startswith('Checks: FAIL head=') and result_line=='Result: exit 137; remaining checks stopped; interrupted by a kill signal, the code was not judged, rerun Checks' and order.read_text()=='before\n':
        passed+=1; print('ok   exit 137 keeps FAIL and says the run was interrupted')
    else: failed+=1; print('FAIL exit 137 receipt',result_line,receipt)
    run('ordinary failure',line('lint')+'\nexit 9',1)
    if 'Result: exit 9; remaining checks stopped\n' in comments.read_text() and 'kill signal' not in comments.read_text():
        passed+=1; print('ok   other exit codes keep their result line')
    else: failed+=1; print('FAIL exit 9 receipt',comments.read_text())
    run('tsc step claims a heavy-gate slot',
        "printf 'tsc --noEmit\\n'; test -d \"$HOME/.cache/heavy-gate/slot-1\"",0)
    run('build step claims weight 2 gate slots',
        "printf 'run build\\n'; test -d \"$HOME/.cache/heavy-gate/slot-1\" -a -d \"$HOME/.cache/heavy-gate/slot-2\"",0)
    # #3024: a "# when:" filter that matches no changed file skips the line before the heavy-gate slot. Every run() changes code.txt and the checks file.
    def expect(name,good,detail=''):
        global passed,failed
        if good: passed+=1; print('ok  ',name)
        else: failed+=1; print('FAIL',name,detail)
    gate_dir=root/'home/.cache/heavy-gate'
    for label,step in (('typecheck','tsc --noEmit'),('build','run build')):
        shutil.rmtree(gate_dir,ignore_errors=True)
        run('unmatched '+label+' filter skips','exit 9; '+step+' # when: web/*, package.json\n'+line('after'),0)
        text=comments.read_text()
        expect('unmatched '+label+' logs the skip in 0s','Command: exit 9; '+step+' # when: web/*,package.json\nSkipped: no matching files changed\nResult: exit 0\nDuration: 0s\n' in text,text)
        expect('unmatched '+label+' takes no heavy-gate slot and the next line runs',not gate_dir.exists() and order.exists() and order.read_text()=='after\n')
    run('matched typecheck filter keeps weight 1',"printf 'tsc --noEmit\\n'; test -d \"$HOME/.cache/heavy-gate/slot-1\" # when: web/*,code.*",0)
    run('matched build filter keeps weight 2',"printf 'run build\\n'; test -d \"$HOME/.cache/heavy-gate/slot-1\" -a -d \"$HOME/.cache/heavy-gate/slot-2\" # when: *.txt",0)
    expect('a matched filter runs the step','Skipped:' not in comments.read_text(),comments.read_text())
    run('a matched filter still fails on a red step','exit 9 # when: code.txt',1)
    shutil.rmtree(gate_dir,ignore_errors=True)
    run('a glob naming a heavy tool passes','true # when: code.txt,playwright/*',0)
    expect('a glob naming a heavy tool takes no slot',not gate_dir.exists())
    for bad in ('# when:','#when:   ','# when: # db','# when: web/*,','# when: ,web/*','# when: web/*,,app/*','# when: web/* app/*','# when: "web/*"','# when: /web/*','# when: ./web/*','# when: web/','# when: web/{a,b}','# when: web/[id]','# when: !web/*','# when : web/*','# when: web/* # self-prot','# when: web/* # when: code.txt'):
        result,_=run('malformed filter is refused: '+bad,line('before')+'\ntrue '+bad,1)
        expect('malformed filter is named and no check runs: '+bad,'malformed "# when:" filter' in result.stdout and 'malformed "# when:" filter' in comments.read_text() and not order.exists(),result.stdout)
    # #1081: tsc step waits when two other heavy jobs hold the host slots.
    tsc_hold_a=subprocess.Popen(['bash',str(pathlib.Path(runner).with_name('heavy-gate.sh')),'--weight','1','--','sleep','30'],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    tsc_hold_b=subprocess.Popen(['bash',str(pathlib.Path(runner).with_name('heavy-gate.sh')),'--weight','1','--','sleep','30'],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    tsc_waiter=None
    try:
        deadline=time.time()+10
        while len(list((root/'home/.cache/heavy-gate').glob('slot-*')))!=2 and time.time()<deadline:
            time.sleep(0.02)
        order.unlink(missing_ok=True); comments.unlink(missing_ok=True)
        conf.write_text("printf 'tsc\\n' >> '"+str(order)+"' # head-checks-tsc\n")
        (repo/'code.txt').write_text('tsc wait\n'); git('add','.'); git('commit','-qm','tsc wait')
        tsc_head=git('rev-parse','HEAD'); env['GH_HEAD']=tsc_head
        tsc_waiter=subprocess.Popen(['bash',runner,'--repo',str(repo),'--pr','7'],env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
        time.sleep(0.25)
        waited_while_two_busy=(not order.exists() and tsc_waiter.poll() is None)
        tsc_hold_a.terminate(); tsc_hold_a.communicate(timeout=10)
        tsc_out=tsc_waiter.communicate(timeout=30)[0]
        if waited_while_two_busy and tsc_waiter.returncode==0 and order.exists() and order.read_text()=='tsc\n':
            passed+=1; print('ok   tsc step waits instead of running beside two others')
        else:
            failed+=1; print('FAIL tsc step wait',waited_while_two_busy,tsc_waiter.returncode if tsc_waiter else None,tsc_out)
    finally:
        for proc in (tsc_hold_a,tsc_hold_b,tsc_waiter):
            if proc is not None and proc.poll() is None:
                proc.terminate(); proc.communicate(timeout=10)
    # #1081: tsc step killed by the OS (exit 137) is retried once when load drops.
    sample_file=root/'sample-load'; sample_file.write_text('0 90\n')
    reader.write_text('''#!/usr/bin/env bash
case "$1" in
  hardware) echo "12 8 1000000000" ;;
  model) echo fixture ;;
  *)
    line=$(head -n 1 "'''+str(sample_file)+'''" 2>/dev/null)
    if [ "$(wc -l < "'''+str(sample_file)+'''" | tr -d ' ')" -gt 1 ]; then
      tail -n +2 "'''+str(sample_file)+'''" > "'''+str(sample_file)+'''.tmp" && mv "'''+str(sample_file)+'''.tmp" "'''+str(sample_file)+'''"
    fi
    echo "${line:-0 90}"
    ;;
esac
'''); reader.chmod(0o755)
    attempts=root/'tsc-attempts'; attempts.unlink(missing_ok=True)
    wait_log=root/'home/.orca/logs/heavy-gate-wait.log'; wait_log.unlink(missing_ok=True)
    tsc_retry_cmd=(
        "n=$(cat '"+str(attempts)+"' 2>/dev/null || echo 0); n=$((n+1)); printf '%s\\n' \"$n\" > '"+str(attempts)+"'; "
        "if [ \"$n\" -eq 1 ]; then printf '25 90\\n0 90\\n' > '"+str(sample_file)+"'; kill -9 $$; fi; "
        "cat '"+str(sample_file)+"' >> '"+str(order)+"' # head-checks-tsc"
    )
    res_retry,retry_head=run('tsc exit 137 retries once when load drops',tsc_retry_cmd,0)
    retry_receipt=comments.read_text() if comments.exists() else ''
    if (res_retry.returncode==0 and attempts.exists() and attempts.read_text().strip()=='2'
            and order.exists() and order.read_text().strip()=='0 90'
            and wait_log.exists() and 'wait_s=' in wait_log.read_text()
            and 'retryable infra failure' in retry_receipt and retry_receipt.startswith('Checks: PASS head='+retry_head)):
        passed+=1; print('ok   tsc exit 137 retries once after load drops and passes')
    else:
        failed+=1; print('FAIL tsc exit 137 retry',res_retry.returncode,attempts.read_text() if attempts.exists() else '',order.read_text() if order.exists() else '',retry_receipt)
    # #1081: tsc step killed by OS on retry too reports Checks: INFRA (retryable infra failure, not a code FAIL).
    attempts.unlink(missing_ok=True); sample_file.write_text('0 90\n'); comments.unlink(missing_ok=True)
    tsc_kill_twice="n=$(cat '"+str(attempts)+"' 2>/dev/null || echo 0); n=$((n+1)); printf '%s\\n' \"$n\" > '"+str(attempts)+"'; kill -9 $$ # head-checks-tsc"
    conf.write_text(tsc_kill_twice+'\n'); (repo/'code.txt').write_text('tsc kill twice\n'); git('add','.'); git('commit','-qm','tsc kill twice')
    infra_head=git('rev-parse','HEAD'); env['GH_HEAD']=infra_head
    res_infra=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','7'],env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    infra_receipt=comments.read_text() if comments.exists() else ''
    if (res_infra.returncode!=0 and attempts.exists() and attempts.read_text().strip()=='2'
            and infra_receipt.startswith('Checks: INFRA head='+infra_head)
            and 'Checks: FAIL' not in infra_receipt
            and 'retryable infra failure' in infra_receipt):
        passed+=1; print('ok   tsc exit 137 twice reports Checks: INFRA (not a code FAIL)')
    else:
        failed+=1; print('FAIL tsc exit 137 twice',res_infra.returncode,attempts.read_text() if attempts.exists() else '',infra_receipt)
    # #2148: a light-only host refusing a heavy step (heavy-gate exit 3) is Checks: SKIPPED (host), never FAIL.
    comments.unlink(missing_ok=True)
    refuse="printf '%s\\n' 'heavy-gate: refused: light-host is a light-only host and takes no heavy step (bun run build); push and let a heavy host run it' >&2; exit 3"
    conf.write_text(refuse+'\n'); (repo/'code.txt').write_text('light host refusal\n'); git('add','.'); git('commit','-qm','light host refusal')
    skip_head=git('rev-parse','HEAD'); env['GH_HEAD']=skip_head
    res_skip=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','7'],env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    skip_receipt=comments.read_text() if comments.exists() else ''
    if (res_skip.returncode!=0 and skip_receipt.startswith('Checks: SKIPPED head='+skip_head) and skip_receipt.split(chr(10))[0].endswith(' (host)')
            and 'Checks: FAIL' not in skip_receipt and 'Result: host refused' in skip_receipt):
        passed+=1; print('ok   a light-only host refusal reports Checks: SKIPPED (host), not FAIL')
    else:
        failed+=1; print('FAIL light-only refusal',res_skip.returncode,skip_receipt)
    run('ref checks do not post',line('ref'),0,False)
    train_heads=base+','+env['GH_HEAD']
    train=subprocess.run(['bash',runner,'--repo',str(repo),'--ref',env['GH_HEAD'],'--base',base,'--config',str(conf),'--train-heads',train_heads],env=env,text=True,capture_output=True)
    if train.returncode==0 and 'Checks: PASS head='+env['GH_HEAD']+' main='+base+' train-heads='+train_heads in train.stdout:
        passed+=1; print('ok   train receipt names train and every PR head')
    else: failed+=1; print('FAIL train receipt',train.stdout,train.stderr)
    (repo/'path with space.txt').write_text('quoted path\n')
    run('local baseline checklist override',line('baseline override'),0,False,True)
    comments.unlink(missing_ok=True)
    rejected=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','7','--config',str(conf)],env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
    if rejected.returncode==1 and not comments.exists(): passed+=1; print('ok   PR cannot override committed checklist')
    else: failed+=1; print('FAIL PR checklist override accepted')
    run('quoted changed paths',"files=({files}); printf '%s\\n' \"${files[@]}\"; test ${#files[@]} -gt 0",0)
    result,_=run('redact database URLs',"printf '%s\\n' 'postgresql://user:password@host/database'",0)
    if 'password@host' not in result.stdout+comments.read_text(): passed+=1; print('ok   database URI is fully redacted')
    else: failed+=1; print('FAIL database URI leaked')
    env['GH_BASE']=git('commit-tree',git('rev-parse',base+'^{tree}'),'-m','unrelated history')
    run('unrelated base refuses checks',line('should not run'),1)
    env['GH_BASE']=base
    run('empty checklist fails closed','# only a comment',1)
    # A PR that adds a path matched by the base's .claude/deploy-guard-paths fails before any check runs.
    (repo/'.claude').mkdir(); (repo/'.claude/deploy-guard-paths').write_text('# deploy refuses these\nweb/.env*\n')
    git('add','.'); git('commit','-qm','deploy guard config'); env['GH_BASE']=git('rev-parse','HEAD')
    run('guarded path is allowed when not added',line('guard clean'),0)
    (repo/'web').mkdir(exist_ok=True); (repo/'web/.env.example').write_text('KEY=\n')
    # T30: a deploy guard refusal checked nothing, so it posts no Checks comment.
    (repo/'code.txt').write_text('guard refusal\n'); conf.write_text(line('guard should not run')+'\n'); git('add','.'); git('commit','-qm','guard refusal'); env['GH_HEAD']=git('rev-parse','HEAD')
    order.unlink(missing_ok=True); comments.unlink(missing_ok=True)
    guarded=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','7'],env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    if guarded.returncode==1 and 'Deploy guard: PR adds web/.env.example' in guarded.stdout and not comments.exists() and not order.exists(): passed+=1; print('ok   deploy guard refusal names the path, posts no comment, no check ran')
    else: failed+=1; print('FAIL deploy guard refusal',guarded.returncode,guarded.stdout,comments.exists())
    env['GH_BASE']=base
    result,_=run('unchecked receipt lists all paths',"printf 'UNCHECKED: jellyfin/Thing.cs\\n'; printf 'UNCHECKED: roku/main.brs\\n'",0)
    if 'Unchecked paths: jellyfin/Thing.cs, roku/main.brs' in comments.read_text(): passed+=1; print('ok   unchecked receipt summary')
    else: failed+=1; print('FAIL missing unchecked receipt summary',comments.read_text())
    # #2866: a skipped browser test never causes a FAIL, so a failing receipt must say so; a passing one needs no note.
    skip_line="printf 'UNCHECKED: a.test.ts (Playwright browser unavailable; rerun on browser host)\\n'"
    note='Skipped, not failed: the unchecked paths above did not run, so they did not cause this FAIL. See the Result line that is not exit 0.'
    run('browser skip alone passes',skip_line,0)
    text=comments.read_text()
    if 'Unchecked paths: a.test.ts (Playwright browser unavailable; rerun on browser host)' in text and 'Skipped, not failed' not in text: passed+=1; print('ok   browser skip is listed and stays PASS')
    else: failed+=1; print('FAIL browser skip receipt',text)
    run('browser skip then a real failure',skip_line+'\nexit 4',1)
    text=comments.read_text()
    if note in text.splitlines() and text.index('Unchecked paths:')<text.index(note) and 'Result: exit 4; remaining checks stopped' in text: passed+=1; print('ok   failing receipt says the skip is not the cause')
    else: failed+=1; print('FAIL failing browser skip receipt',text)
    run('cut receipt keeps the skip note',skip_line+"\nfor i in {1..20}; do head -c 3000 /dev/zero | tr '\\0' x; echo; done; exit 4",1)
    text=comments.read_text()
    if 'Receipt cut to fit' in text and note in text.splitlines(): passed+=1; print('ok   cut receipt keeps the skip note')
    else: failed+=1; print('FAIL cut receipt lost the skip note',text[:900])
    run('failure with nothing skipped has no note','exit 4',1)
    if 'Skipped, not failed' not in comments.read_text(): passed+=1; print('ok   no skip note without a skip')
    else: failed+=1; print('FAIL skip note without a skip')
    result,_=run('selection remains visible after verbose tests', "printf 'Scoped tests: 3\\nSelected: ./notification-service.test.ts\\nSelected: ./no-update-many-claims-contract.test.ts\\nSelected: ./route.test.ts\\n'; for i in {1..30}; do echo test-output; done",0)
    if all(name in comments.read_text().splitlines() for name in ['Scoped tests: 3','Selected: ./notification-service.test.ts','Selected: ./no-update-many-claims-contract.test.ts','Selected: ./route.test.ts']): passed+=1; print('ok   scoped selection survives output tail')
    else: failed+=1; print('FAIL scoped selection was truncated')
    # #2949: hundreds of Selected lines must not push the failing test and its assertion out of a cut receipt.
    selected='for i in {1..250}; do echo "Selected: ./src/modules/orders/components/checkout/summary/some-long-component-name-$i.test.tsx"; done; '
    def cut_ok(text,head,verdict):
        rows=text.splitlines()
        return (len(text)<=20000 and 'Receipt cut to fit' in text and rows[0].startswith('Checks: '+verdict+' head='+head) and rows[-1].startswith('Total: ')
                and any(r.startswith('[... ') and r.endswith(' lines omitted]') for r in rows)
                and 'Tests executed: 41' in rows and 'Load errors: 0' in rows and 0<sum(r.startswith('Selected: ') for r in rows)<250)
    block=['error: expect(received).toBe(expected)','Expected: 3','Received: 4','      at total (./src/orders/total.test.ts:12:5)']
    names=['orders > case %d keeps the total' % i for i in range(1,31)]
    shown="".join("echo '(fail) %s'; " % n for n in names)+"".join("echo '%s'; " % l for l in block)+"echo '(fail) orders > last case'; echo ' 10 pass'; echo ' 31 fail'; "
    _,cut_head=run('cut failing receipt with 250 selected files',"echo 'bun test v1.0.0'; "+selected+shown+'exit 1',1)
    text=comments.read_text(); rows=text.splitlines()
    result_at=rows.index('Result: exit 1; remaining checks stopped')
    if cut_ok(text,cut_head,'FAIL') and rows[result_at+1].startswith('Duration: ') and all(l in rows for l in block+names+['Failing tests:','(fail) orders > last case']):
        passed+=1; print('ok   cut failing receipt keeps the failing tests and the assertion')
    else: failed+=1; print('FAIL cut failing receipt',len(text),[l for l in block+names if l not in rows],rows[:6],rows[-6:])
    _,cut_head=run('cut passing receipt with 250 selected files',"echo 'bun test v1.0.0'; "+selected+"echo ' 41 pass'",0)
    text=comments.read_text()
    if cut_ok(text,cut_head,'PASS') and 'Result: exit 0' in text.splitlines(): passed+=1; print('ok   cut passing receipt keeps its shape')
    else: failed+=1; print('FAIL cut passing receipt',len(text),text[:600],text[-600:])
    # Run both real repository checklists against committed component fixtures.
    tools_home=root/'home/dotfiles/script'; tools_home.mkdir(parents=True,exist_ok=True)
    (tools_home/'run-scoped-tests.py').symlink_to(pathlib.Path(runner).with_name('run-scoped-tests.py'))
    tool_log=root/'tool-calls'
    for tool in ['bun','bunx']:
        path=binpath/tool
        path.write_text('#!/usr/bin/env python3\nimport pathlib,sys\nwith open('+repr(str(tool_log))+', "a") as f: f.write(str(pathlib.Path.cwd())+" "+" ".join(sys.argv[1:])+"\\n")\n')
        path.chmod(0o755)
    for component in ['web','web2/projb_web','marketing','bin','projb_op/bin','jellyfin','roku','.github/workflows']:
        (repo/component).mkdir(parents=True,exist_ok=True)
        (repo/component/'.keep').write_text('fixture')
    for path,contents in {'marketing/src.ts':'export const x = 1;', 'bin/task.ts':'export const x = 1;', 'bin/task.test.ts':'', 'projb_op/bin/task.py':'x = 1', 'jellyfin/Thing.cs':'class Thing {}', 'roku/main.brs':'', '.github/workflows/build.yml':'name: Build'}.items():
        (repo/path).write_text(contents)
    for project in ['proja','projb']:
        default=pathlib.Path(runner).resolve().parents[3]/project/'merge-gates/.agents/head-checks.conf'
        checklist=pathlib.Path(os.environ.get(project.upper().replace('.', '_')+'_CHECKLIST', str(default)))
        if not checklist.is_file():
            print('skip',project,'optional sibling checklist integration (set '+project.upper().replace('.', '_')+'_CHECKLIST)')
            continue
        result,_=run(project+' real component checklist',checklist.read_text(),0)
        summary=comments.read_text()
        if 'Unchecked paths:' in summary and 'jellyfin/Thing.cs' in summary and 'roku/main.brs' in summary and 'Unsupported check scope' not in summary:
            passed+=1; print('ok  ',project,'unchecked components remain mergeable')
        else: failed+=1; print('FAIL',project,'component coverage receipt',summary)
    git('update-ref','refs/remotes/origin/main',env['GH_HEAD'])
    historical=subprocess.run(['bash',runner,'--repo',str(repo),'--ref',env['GH_HEAD']],env=env,text=True,capture_output=True)
    if historical.returncode==1 and '--base' in historical.stdout+historical.stderr: passed+=1; print('ok   historical ref requires base')
    else: failed+=1; print('FAIL historical ref accepted',historical.stdout,historical.stderr)
    conf.write_text(line('explicit base')+'\n'); git('add','.agents/head-checks.conf'); git('commit','-qm','explicit base config')
    explicit=subprocess.run(['bash',runner,'--repo',str(repo),'--ref',env['GH_HEAD'],'--base',base,'--config',str(conf)],env=env,text=True,capture_output=True)
    if explicit.returncode==0: passed+=1; print('ok   historical ref with explicit base')
    else: failed+=1; print('FAIL explicit base',explicit.stdout,explicit.stderr)
    # #3038: each run has its own worktree. Two runs meet inside their steps, so neither waited for the other, even with a
    # live _checks.lock left by an older version, and both worktrees are gone afterwards.
    import re
    ws=root/'home/orca/workspaces/fixture'; run_name=re.compile(r'_checks-run-(\d+)-[A-Za-z0-9]+')
    leftovers=lambda: sorted(p.name for p in ws.glob('_checks-run-*'))
    def commit(text,message):
        conf.write_text(text+'\n'); git('add','.'); git('commit','-qm',message); env['GH_HEAD']=git('rev-parse','HEAD')
    def start(extra=None):
        return subprocess.Popen(['bash',runner,'--repo',str(repo),'--ref','HEAD','--base',base],env={**env,**(extra or {})},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    def check(extra=None):
        proc=start(extra); out=proc.communicate(timeout=60)[0]; return proc.returncode,out
    expect('earlier runs left no worktree',leftovers()==[] and len(git('worktree','list').splitlines())==1,leftovers())
    meet=root/'meet'; meet.mkdir()
    commit('pwd > "'+str(meet)+'/$$"; for _ in $(seq 1 300); do [ "$(ls "'+str(meet)+'" | wc -l)" -lt 2 ] || exit 0; sleep 0.1; done; exit 1','meet')
    legacy=ws/'_checks.lock'; legacy.mkdir(); (legacy/'pid').write_text(str(os.getpid()))
    procs=[start(),start()]; outs=[p.communicate(timeout=90)[0] for p in procs]
    shutil.rmtree(legacy)
    places=[pathlib.Path(p.read_text().strip()) for p in meet.iterdir()]
    expect('two runs execute at the same time',[p.returncode for p in procs]==[0,0],outs)
    expect('each run has its own worktree, named after its pid',len(set(places))==2 and sorted(int(run_name.fullmatch(p.name).group(1)) for p in places)==sorted(p.pid for p in procs),places)
    expect('both worktrees are removed on exit',leftovers()==[] and len(git('worktree','list').splitlines())==1,leftovers())
    commit('exit 4','failing'); code,out=check()
    expect('a failing run removes its worktree',code==1 and leftovers()==[],out)
    running=root/'running'; commit('touch "'+str(running)+'"; sleep 60','cancelled'); proc=start(); deadline=time.time()+30
    while not running.exists() and time.time()<deadline: time.sleep(0.05)
    during=leftovers(); proc.terminate(); out=proc.communicate(timeout=60)[0]
    expect('a cancelled run removes its worktree',running.exists() and len(during)==1 and proc.returncode!=0 and leftovers()==[],(during,leftovers(),out))
    # The startup sweep: a dead pid's directory goes; a live pid's, a symlink and any other name stay.
    dead=subprocess.Popen(['true']); dead.wait()
    git('worktree','add','-q','--detach',str(ws/f'_checks-run-{dead.pid}-git'),'HEAD')
    git('worktree','lock',str(ws/f'_checks-run-{dead.pid}-git'))
    sealed=ws/f'_checks-run-{dead.pid}-sealed'; (sealed/'ro').mkdir(parents=True); (sealed/'ro/file').write_text('x'); (sealed/'ro').chmod(0o555)
    staging=ws/f'_checks-nm-cache/.tmp-{dead.pid}-old'; staging.mkdir(parents=True)
    outside=root/'outside'; outside.mkdir(); (outside/'keep').write_text('keep')
    kept=[ws/f'_checks-run-{os.getpid()}-live',ws/'_checks',ws/f'_checks-run-{dead.pid}',ws/'_checks-run-x-1',ws/f'_checks-nm-cache/.tmp-{os.getpid()}-live']
    for path in kept: path.mkdir(parents=True,exist_ok=True); (path/'keep').write_text('keep')
    link=ws/f'_checks-run-{dead.pid}-link'; link.symlink_to(outside)
    commit(line('sweep'),'sweep'); code,out=check()
    expect('directories of a dead pid are swept',code==0 and not any(p.exists() for p in (ws/f'_checks-run-{dead.pid}-git',sealed,staging)) and len(git('worktree','list').splitlines())==1,out)
    expect('a live pid and other names are left alone',all((p/'keep').is_file() for p in kept),[str(p) for p in kept if not (p/'keep').is_file()])
    expect('a symlink is not followed or removed',link.is_symlink() and (outside/'keep').is_file())
    link.unlink()
    for path in kept: shutil.rmtree(path)
    # The node_modules cache. The step installs only when node_modules is missing, then spoils its own copy.
    cache=ws/'_checks-nm-cache'; shutil.rmtree(cache); installs=root/'installs'; copies=root/'copies'
    (binpath/'cp').write_text('#!/bin/sh\necho "$*" >> "'+str(copies)+'"\nexec /bin/cp "$@"\n'); (binpath/'cp').chmod(0o755)
    install='[ -d web/node_modules/pkg ] || { mkdir -p web/node_modules/pkg web/node_modules/.cache; echo good > web/node_modules/pkg/a; echo x >> "'+str(installs)+'"; }; [ "$(cat web/node_modules/pkg/a)" = good ]; echo bad > web/node_modules/pkg/a.new; '
    def lockfile(text,step=install+'true',message='lock'):
        (repo/'web').mkdir(exist_ok=True); (repo/'web/bun.lock').write_text(text); commit('# app-dir: web\n'+step,message+' '+text)
        return cache/('web-'+hashlib.sha256(text.encode()).hexdigest())
    count=lambda: len(installs.read_text().split()) if installs.exists() else 0
    entries=lambda: sorted(p.name for p in cache.iterdir()) if cache.exists() else []
    one=lockfile('one',install+'exit 5'); code,out=check()
    expect('a failing run saves no cache entry',code==1 and count()==1 and entries()==[],entries())
    one=lockfile('one'); code,out=check({'HEAD_CHECKS_NM_CACHE':'0'})
    expect('HEAD_CHECKS_NM_CACHE=0 saves nothing',code==0 and count()==2 and entries()==[],out)
    code,out=check()
    expect('the first passing run saves the entry, without .cache',code==0 and count()==3 and entries()==[one.name] and (one/'node_modules/pkg/a').read_text()=='good\n' and not (one/'node_modules/.cache').exists() and 'node_modules cache: miss '+one.name in out,(out,entries()))
    # The saving run's own files moved with it; from here on the entry must not change.
    lockfile('one',install.replace('a.new','a')+'echo more > web/node_modules/pkg/b','mutate')
    tree=lambda top: {str(p.relative_to(top)):p.read_text() for p in top.rglob('*') if p.is_file()}
    before=tree(one); copies.unlink(missing_ok=True); code,out=check()
    expect('the next run clones the entry and does not install',code==0 and count()==3 and 'node_modules cache: hit '+one.name in out,out)
    expect('a run that changes its clone leaves the entry as it was',tree(one)==before,tree(one))
    flags='-Rc ' if sys.platform=='darwin' else '-a --reflink=auto '
    expect('the clone is copy-on-write',copies.exists() and any(l.startswith(flags) for l in copies.read_text().splitlines()),copies.read_text() if copies.exists() else '')
    code,out=check({'HEAD_CHECKS_NM_CACHE':'0'})
    expect('HEAD_CHECKS_NM_CACHE=0 ignores an entry',code==0 and count()==4 and 'node_modules cache' not in out,out)
    two=lockfile('two'); check(); lockfile('one'); check(); three=lockfile('three'); code,out=check()
    expect('only the two most recently used lockfiles are kept',code==0 and entries()==sorted([one.name,three.name]),entries())
    (three/'bun.lock').write_text('spoiled'); code,out=check()
    expect('an entry that fails validation is replaced, not used',code==0 and count()==7 and (three/'bun.lock').read_text()=='three' and entries()==sorted([one.name,three.name]),(count(),entries(),out))
    lockfile('four',install+'echo changed > web/bun.lock'); code,out=check()
    expect('a run that rewrites bun.lock saves nothing',code==0 and entries()==sorted([one.name,three.name]),entries())
    # #3583: nm_cache_restore must not recreate a just-pruned cache entry as an empty file,
    # while an existing entry still has its mtime bumped on hit.
    real_touch=shutil.which('touch')
    (binpath/'touch').write_text(
        '#!/bin/sh\n'
        'if [ -n "${HEAD_CHECKS_TEST_DROP_BEFORE_TOUCH:-}" ]; then\n'
        '  for a in "$@"; do\n'
        '    [ "${a%/}" = "$HEAD_CHECKS_TEST_DROP_BEFORE_TOUCH" ] && rm -rf "$HEAD_CHECKS_TEST_DROP_BEFORE_TOUCH"\n'
        '  done\n'
        'fi\n'
        f'exec "{real_touch}" "$@"\n'
    )
    (binpath/'touch').chmod(0o755)
    old_mtime=time.time()-3600
    os.utime(one,(old_mtime,old_mtime))
    lockfile('one')
    code,out=check()
    expect('an existing cache folder is marked as recently used on hit',
           code==0 and one.is_dir() and one.stat().st_mtime>old_mtime and 'node_modules cache: hit '+one.name in out,
           (code,one.is_dir(),one.stat().st_mtime if one.exists() else None,old_mtime,out))
    lockfile('one',install+'exit 5','pruned before touch')
    code,out=check({'HEAD_CHECKS_TEST_DROP_BEFORE_TOUCH':str(one)})
    expect('a cache folder gone before touch leaves no file in its place',
           code==1 and not one.exists() and not one.is_symlink() and 'node_modules cache: hit '+one.name in out,
           (code,one.exists(),one.is_file(),out))
    lockfile('one',install+': resave','resave')
    code,out=check()
    expect('a cache entry removed before touch can be saved again cleanly',
           code==0 and one.is_dir() and 'could not save' not in out,
           (code,one.is_dir(),out))
    (binpath/'touch').unlink()
    shutil.rmtree(cache); cache.symlink_to(outside); lockfile('one'); code,out=check()
    expect('a symlinked cache directory is never written',code==0 and sorted(p.name for p in outside.iterdir())==['keep'],out)
    cache.unlink(); (binpath/'cp').unlink()
    git('rm','-rq','web'); (repo/'bun.lock').write_text('root'); commit('mkdir -p node_modules/pkg','root lock'); code,out=check()
    expect('a root bun.lock needs no app-dir line',code==0 and entries()==['root-'+hashlib.sha256(b'root').hexdigest()],(out,entries()))
    git('rm','-q','bun.lock'); commit(line('reuse'),'reuse config')
    expect('no cache run left a worktree',leftovers()==[],leftovers())
    # The persisted machine budget.
    settings=root/'home/.config/heavy-gate/slots.conf'; settings.parent.mkdir(parents=True)
    fingerprint=hashlib.sha256(json.dumps({'hw.model':'fixture','hw.ncpu':12,'hw.memsize':1024**3},sort_keys=True).encode()).hexdigest()
    def limits(slots):
        settings.write_text(f'slots={slots}\nload_max=12\n# fingerprint={fingerprint}\n')
    def invoke(extra=None):
        return subprocess.run(['bash',runner,'--repo',str(repo),'--ref',git('rev-parse','HEAD'),'--base',base,'--config',str(conf)],env={**env,**(extra or {})},text=True,capture_output=True,timeout=30)
    limits(3)
    order.unlink(missing_ok=True)
    ungated=invoke()
    if ungated.returncode==0 and order.exists():
        passed+=1; print('ok   head-checks runs without a whole-run gate slot')
    else: failed+=1; print('FAIL ungated head-checks',ungated.stdout,ungated.stderr)
    settings.write_text(settings.read_text().replace('# fingerprint=','# old='))
    gate=str(pathlib.Path(runner).with_name('heavy-gate.sh'))
    mismatch=subprocess.run(['bash',gate,'--measure','--','true'],env=env,text=True,capture_output=True)
    if mismatch.returncode==0 and mismatch.stderr.count('recalibrate')==1:
        passed+=1; print('ok   measure mode warns once on hardware mismatch and falls back')
    else: failed+=1; print('FAIL fingerprint fallback',mismatch.stdout,mismatch.stderr)
    # dotfiles runs without heavy-gate.py even when every heavy-gate slot is held.
    limits(3)
    dotrepo=root/'dotfiles'; dotrepo.mkdir()
    subprocess.run(['git','-C',str(dotrepo),'init','-q'],check=True)
    subprocess.run(['git','-C',str(dotrepo),'config','user.name','Fixture'],check=True)
    subprocess.run(['git','-C',str(dotrepo),'config','user.email','fixture@example.invalid'],check=True)
    (dotrepo/'.agents').mkdir()
    (dotrepo/'.agents/head-checks.conf').write_text("printf 'playwright\\n' >/dev/null; ls -d \"$HOME\"/.cache/heavy-gate/slot-* 2>/dev/null | wc -l | tr -d ' ' > '"+str(order)+"'\n")
    (dotrepo/'README.md').write_text('base\n')
    subprocess.run(['git','-C',str(dotrepo),'add','.'],check=True)
    subprocess.run(['git','-C',str(dotrepo),'commit','-qm','base'],check=True)
    dotbase=subprocess.check_output(['git','-C',str(dotrepo),'rev-parse','HEAD'],text=True).strip()
    subprocess.run(['git','-C',str(dotrepo),'update-ref','refs/remotes/origin/main',dotbase],check=True)
    (dotrepo/'README.md').write_text('change\n')
    subprocess.run(['git','-C',str(dotrepo),'commit','-qam','change'],check=True)
    dothead=subprocess.check_output(['git','-C',str(dotrepo),'rev-parse','HEAD'],text=True).strip()
    heavy=subprocess.Popen(['bash',str(pathlib.Path(runner).with_name('heavy-gate.sh')),'--weight','3','--','sleep','30'],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    try:
        deadline=time.time()+10
        while len(list((root/'home/.cache/heavy-gate').glob('slot-*')))!=3 and time.time()<deadline:
            time.sleep(0.02)
        order.unlink(missing_ok=True); comments.unlink(missing_ok=True)
        dotrun=subprocess.run(['bash',runner,'--repo',str(dotrepo),'--pr','7'],env={**env,'GH_BASE':dotbase,'GH_HEAD':dothead},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=15)
        if dotrun.returncode==0 and comments.read_text().startswith('Checks: PASS head='+dothead) and order.read_text().strip()=='3':
            passed+=1; print('ok   dotfiles skips heavy-gate even while all heavy-gate slots are full')
        else: failed+=1; print('FAIL dotfiles heavy-gate bypass',dotrun.returncode,dotrun.stdout,order.read_text() if order.exists() else '')
    finally:
        if heavy.poll() is None: heavy.terminate()
        heavy.communicate(timeout=10)
    # #3331: head-checks deduplication per head_sha (existing Checks: PASS, active per-head lock, pre-post race, force recheck on moved main).
    dedup_gh=root/'dedup-bin'; dedup_gh.mkdir()
    dedup_count=root/'dedup-comment-count'
    dedup_views=root/'dedup-view-count'
    (dedup_gh/'gh').write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
if sys.argv[1:3] == ['pr', 'view']:
    vf = pathlib.Path(os.environ['DEDUP_VIEWS'])
    n = int(vf.read_text()) + 1 if vf.exists() else 1
    vf.write_text(str(n))
    comments = json.loads(os.environ.get('DEDUP_COMMENTS_LATE', '[]')) if (n > 1 and 'DEDUP_COMMENTS_LATE' in os.environ) else json.loads(os.environ.get('DEDUP_COMMENTS', '[]'))
    print(json.dumps({'headRefOid': os.environ['GH_HEAD'], 'baseRefOid': os.environ['GH_BASE'], 'headRefName': 'topic', 'title': 't', 'comments': comments}))
elif sys.argv[1:3] == ['pr', 'comment']:
    cf = pathlib.Path(os.environ['DEDUP_COUNT'])
    cf.write_text(str((int(cf.read_text()) if cf.exists() else 0) + 1))
    lock_probe = os.environ.get('DEDUP_LOCK_PATH')
    lock_seen = os.environ.get('DEDUP_LOCK_SEEN')
    if lock_probe and lock_seen:
        pathlib.Path(lock_seen).write_text('1' if pathlib.Path(lock_probe).is_dir() else '0')
    pathlib.Path(os.environ['COMMENTS']).write_text(pathlib.Path(sys.argv[sys.argv.index('--body-file')+1]).read_text())
else:
    sys.exit(1)
''')
    (dedup_gh/'gh').chmod(0o755)
    dedup_env=dict(env, PATH=str(dedup_gh)+os.pathsep+env['PATH'], DEDUP_COUNT=str(dedup_count), DEDUP_VIEWS=str(dedup_views), HEAD_CHECKS_TRIGGER_REVIEW='0')
    commit(line('dedup-step'), 'dedup-base')
    dedup_head=env['GH_HEAD']
    dedup_env['GH_HEAD']=dedup_head
    dedup_env['GH_BASE']=base
    # 1. Existing Checks: PASS for same (head, main) skips run and posts no duplicate comment.
    pass_comment=json.dumps([{'body': f'Checks: PASS head={dedup_head} main={base}\n', 'createdAt': '2026-12-30T00:00:00Z'}])
    order.unlink(missing_ok=True); comments.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True)
    r_dup=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':pass_comment},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    expect('existing Checks: PASS at head skips duplicate run and posts no comment',
           r_dup.returncode==0 and not order.exists() and not dedup_count.exists() and 'skipping duplicate run' in r_dup.stdout, r_dup.stdout)
    # 2. Explicit force recheck with unchanged main STILL skips.
    order.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True)
    r_same_main=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':pass_comment,'HEAD_CHECKS_FORCE_RECHECK':'1'},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    expect('force recheck still skips when main has not moved',
           r_same_main.returncode==0 and not order.exists() and not dedup_count.exists() and 'skipping duplicate run' in r_same_main.stdout, r_same_main.stdout)
    # 3. Explicit force recheck when main moved DOES run and post.
    old_main_comment=json.dumps([{'body': f'Checks: PASS head={dedup_head} main=' + ('0'*40) + '\n', 'createdAt': '2026-12-30T00:00:00Z'}])
    order.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True)
    r_moved=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':old_main_comment,'HEAD_CHECKS_FORCE_RECHECK':'1'},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    expect('force recheck runs when main moved past the prior receipt',
           r_moved.returncode==0 and order.exists() and dedup_count.exists() and dedup_count.read_text().strip()=='1', r_moved.stdout)
    # 4a. Active in-flight per-(PR, head) lock held past wait fails closed (non-zero, no Checks: PASS bypass).
    head_lock_dir=ws/f'_checks-pr77-{dedup_head[:12]}.lock'
    head_lock_dir.mkdir(parents=True, exist_ok=True); (head_lock_dir/'pid').write_text(str(os.getpid()))
    order.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True)
    r_locked=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':'[]','HEAD_CHECKS_WAIT_SECONDS':'1'},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    still_held=head_lock_dir.is_dir()
    shutil.rmtree(head_lock_dir)
    expect('active per-(PR, head) lock timeout fails closed without reporting success',
           r_locked.returncode!=0 and still_held and not order.exists() and not dedup_count.exists() and 'refusing without Checks: PASS' in r_locked.stdout, r_locked.stdout)
    # 4b. Waiting for an active lock that lands Checks: PASS exits 0 without running checks or duplicating the comment.
    import threading
    head_lock_dir.mkdir(parents=True, exist_ok=True); (head_lock_dir/'pid').write_text(str(os.getpid()))
    order.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True)
    t_pass=threading.Timer(0.5, lambda: shutil.rmtree(head_lock_dir, ignore_errors=True))
    t_pass.start()
    try:
        r_wait_pass=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':'[]','DEDUP_COMMENTS_LATE':pass_comment,'HEAD_CHECKS_WAIT_SECONDS':'5'},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    finally:
        t_pass.cancel(); shutil.rmtree(head_lock_dir, ignore_errors=True)
    expect('waiter on active per-(PR, head) lock skips and exits 0 once Checks: PASS exists',
           r_wait_pass.returncode==0 and not order.exists() and not dedup_count.exists() and not head_lock_dir.exists() and 'already has Checks: PASS after waiting' in r_wait_pass.stdout, r_wait_pass.stdout)
    # 4c. Waiting for an active lock that ends without Checks: PASS runs checks instead of reporting false success.
    fail_comment=json.dumps([{'body': f'Checks: FAIL head={dedup_head} main={base}\n', 'createdAt': '2026-12-30T00:00:00Z'}])
    head_lock_dir.mkdir(parents=True, exist_ok=True); (head_lock_dir/'pid').write_text(str(os.getpid()))
    order.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True)
    t_fail=threading.Timer(0.5, lambda: shutil.rmtree(head_lock_dir, ignore_errors=True))
    t_fail.start()
    try:
        r_wait_nopass=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':'[]','DEDUP_COMMENTS_LATE':fail_comment,'HEAD_CHECKS_WAIT_SECONDS':'5'},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    finally:
        t_fail.cancel(); shutil.rmtree(head_lock_dir, ignore_errors=True)
    expect('waiter on active per-(PR, head) lock runs checks when holder ends without Checks: PASS',
           r_wait_nopass.returncode==0 and order.exists() and dedup_count.exists() and dedup_count.read_text().strip()=='1' and not head_lock_dir.exists(), r_wait_nopass.stdout)
    # 5. Pre-post race: Checks: PASS lands while this run executes -> skips duplicate gh pr comment.
    order.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True)
    r_race=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':'[]','DEDUP_COMMENTS_LATE':pass_comment},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    expect('pre-post Checks: PASS suppresses duplicate gh pr comment',
           r_race.returncode==0 and order.exists() and not dedup_count.exists() and 'skipping duplicate comment' in r_race.stdout, r_race.stdout)
    # 6. Per-head lock stays held while gh pr comment posts the receipt and is removed after the run.
    dedup_lock_seen=root/'dedup-lock-seen'
    order.unlink(missing_ok=True); dedup_count.unlink(missing_ok=True); dedup_views.unlink(missing_ok=True); dedup_lock_seen.unlink(missing_ok=True)
    r_lock_order=subprocess.run(['bash',runner,'--repo',str(repo),'--pr','77'],env={**dedup_env,'DEDUP_COMMENTS':'[]','DEDUP_LOCK_PATH':str(head_lock_dir),'DEDUP_LOCK_SEEN':str(dedup_lock_seen)},text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    expect('per-(PR, head) lock exists during gh pr comment and is removed after run',
           r_lock_order.returncode==0 and dedup_lock_seen.exists() and dedup_lock_seen.read_text().strip()=='1' and not head_lock_dir.exists(),
           f'rc={r_lock_order.returncode} seen={dedup_lock_seen.read_text().strip() if dedup_lock_seen.exists() else "missing"} exists_after={head_lock_dir.exists()} out={r_lock_order.stdout}')
print(f'passed {passed}, failed {failed}')
sys.exit(bool(failed))
PY
help_out=$(bash "$(cd "$(dirname "$0")/.." && pwd)/head-checks.sh" --help 2>&1) || { echo "FAIL --help exits 0"; exit 1; }
for f in --repo --pr --ref --base --config --train-heads; do
  [[ "$help_out" == *"$f"* ]] || { echo "FAIL --help lists $f"; exit 1; }
done
echo "ok   --help lists every flag"

# --help must not run the dotfiles preflight (session-sync fetches origin/main): copy the script beside a marking stub.
hc_root=$(cd "$(dirname "$0")/.." && pwd)
help_dir=$(mktemp -d)
mkdir -p "$help_dir/lib"
cp "$hc_root/head-checks.sh" "$help_dir/head-checks.sh"
cp "$hc_root/lib/dotfiles-fresh.sh" "$help_dir/lib/dotfiles-fresh.sh"
printf '#!/usr/bin/env bash\ntouch "%s/synced"\n' "$help_dir" > "$help_dir/session-sync.sh"
for flag in --help -h; do
  rm -f "$help_dir/synced"
  help_out=$(env -u DOTFILES_FRESH_DONE bash "$help_dir/head-checks.sh" "$flag" 2>&1) || { echo "FAIL $flag exits 0"; exit 1; }
  [[ "$help_out" == *"Usage: head-checks.sh"* ]] || { echo "FAIL $flag prints usage"; exit 1; }
  [ ! -e "$help_dir/synced" ] || { echo "FAIL $flag ran session-sync (network call)"; exit 1; }
done
rm -rf "$help_dir"
echo "ok   --help and -h make no session-sync call"
