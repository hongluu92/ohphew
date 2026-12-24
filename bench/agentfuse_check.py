import os, sys, subprocess, shutil, json
sys.path.insert(0, sys.argv[1]); from tree import *
L="/private/tmp/agent-undo-lab"; W=L+"/vol/afw"; 
env=dict(os.environ, HOME=L+"/home", AFUSE_VAULT_DIR=L+"/vol/afvault", AFUSE_TRASH_DIR=L+"/vol/aftrash", TMPDIR=L+"/tmp")
def af(*a):
    r=subprocess.run(["sandbox-exec","-f",L+"/lab.sb",L+"/afuse-src/target/release/afuse",*a],cwd=W,env=env,capture_output=True,text=True)
    print("$ afuse",*a,"->",r.returncode); print("  "+(r.stdout+r.stderr).strip().replace("\n","\n  ")[:1500]); return r
shutil.rmtree(W,ignore_errors=True); os.makedirs(W+"/Hoá đơn/sub"); os.makedirs(L+"/vol/aftrash",exist_ok=True)
open(W+"/Hoá đơn/tháng 1.txt","w").write("one"); open(W+"/Hoá đơn/sub/a.txt","w").write("a"*5000)
open(W+"/plan.txt","w").write("original"); open(W+"/keep.txt","w").write("keep"); os.chmod(W+"/keep.txt",0o640)
os.symlink("plan.txt",W+"/link"); subprocess.run(["xattr","-w","com.test.tag","red",W+"/plan.txt"])
os.makedirs(W+"/node_modules/x"); open(W+"/node_modules/x/i.js","w").write("dep")
b=describe(W); af("snap","-m","before")
shutil.rmtree(W+"/Hoá đơn"); open(W+"/plan.txt","w").write("agent"); os.rename(W+"/keep.txt",W+"/kept.txt"); open(W+"/new.txt","w").write("new"); shutil.rmtree(W+"/node_modules")
af("diff","latest")
open(W+"/plan.txt","a").write(" + USER NEWER WORK")
mid=describe(W); af("restore","latest"); a=describe(W)
print("after restore vs before:"); print("\n".join(diff(b,a)) or "identical")
af("list")
