#!/usr/bin/env python3
"""Run inside the controller; credentials stay in its existing environment."""
import base64
import http.cookiejar
import json
import sys
import subprocess
import time
import urllib.request

container = subprocess.check_output(['docker', 'compose', 'ps', '-q', 'jenkins-controller'], text=True).strip()
config = json.loads(subprocess.check_output(['docker', 'inspect', container], text=True))[0]
env = dict(item.split('=', 1) for item in config['Config']['Env'])
auth = base64.b64encode((env['JENKINS_ADMIN_ID'] + ':' + env['JENKINS_ADMIN_PASSWORD']).encode()).decode()
client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
client.addheaders = [('Authorization', 'Basic ' + auth)]
base = 'http://127.0.0.1:8080/'

def request(path, data=None, headers=None):
    with client.open(urllib.request.Request(base + path, data=data, headers=headers or {}), timeout=20) as response:
        return response.read()

crumb = json.loads(request('crumbIssuer/api/json'))
headers = {crumb['crumbRequestField']: crumb['crumb']}
if sys.argv[1] == 'resume':
    request('cancelQuietDown', b'', headers)
    print('Jenkins accepts builds.')
elif sys.argv[1] == 'drain':
    request('quietDown', b'', headers)
    deadline = time.monotonic() + 3600
    while True:
        data = json.loads(request('computer/api/json?tree=computer[executors[currentExecutable[url]],oneOffExecutors[currentExecutable[url]]]'))
        busy = sum(bool(e.get('currentExecutable')) for c in data['computer'] for key in ('executors', 'oneOffExecutors') for e in c.get(key, []))
        if not busy:
            print('Jenkins is quiet; all executors are idle.')
            break
        if time.monotonic() >= deadline:
            sys.exit('Timed out waiting for builds. Jenkins remains quiet; run start to resume.')
        print(f'Waiting for {busy} active executor(s)...', flush=True)
        time.sleep(10)
elif sys.argv[1] == 'ready':
    deadline = time.monotonic() + 300
    while True:
        data = json.loads(request('computer/api/json?tree=computer[displayName,offline]'))
        if any(c['displayName'] == env['JENKINS_AGENT_NAME'] and not c['offline'] for c in data['computer']):
            print('Jenkins agent is online.')
            break
        if time.monotonic() >= deadline:
            sys.exit('Jenkins agent did not connect within five minutes.')
        time.sleep(5)
else:
    sys.exit('Expected resume, drain, or ready')
