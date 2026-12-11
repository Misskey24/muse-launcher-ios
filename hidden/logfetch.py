import json, sys, urllib.request, urllib.error
sys.path.insert(0, "/opt/muse/skills/custom-connector-setup/bin")
from dynamic_credentials import add_surrogate_to_request
API = "https://api.github.com/repos/Misskey24/muse-launcher-ios"
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a): return None
def call(url):
    req = urllib.request.Request(url)
    req.add_header("Accept", "application/vnd.github+json")
    add_surrogate_to_request(req, "custom.github", allowed_hosts=["api.github.com", "github.com"])
    try:
        with urllib.request.build_opener(NoRedirect()).open(req, timeout=60) as r:
            return r.status, r.headers, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read()
run_id = sys.argv[1]
status, _, body = call(f"{API}/actions/runs/{run_id}/jobs")
job_id = json.loads(body)["jobs"][0]["id"]
print("job", job_id)
status, headers, body = call(f"{API}/actions/jobs/{job_id}/logs")
print("logs status", status)
loc = headers.get("Location")
if loc:
    with urllib.request.urlopen(loc, timeout=60) as r:
        text = r.read().decode(errors="replace")
    open("/tmp/build.log", "w").write(text)
    for line in text.splitlines():
        if "error:" in line:
            print(line[:400])
