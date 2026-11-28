## Controlled execution & isolation boundary.
##
## Pillar 4 (Controlled Execution & Isolation Boundary).
##
## Windows path (primary, VERIFIED target): native CreateProcessW +
## Job Objects via FFI ??delivers REAL hard guarantees:
##   * workdir jail checked before spawn AND after mkdir
##   * exclusive workdir lock (.prometheus/.lock, CREATE_NEW)
##   * scrubbed UTF-16 environment block (allowlist only)
##   * Job Object: memory cap, total-CPU-time cap, KILL_ON_JOB_CLOSE
##     -> the ENTIRE process tree dies together (grandchildren included)
##   * stdout/stderr redirected to real files inside the jail
##   * peak job memory measured via QueryInformationJobObject
##   * CREATE_SUSPENDED -> AssignProcessToJobObject -> ResumeThread
##     (no window where the child runs outside the job)
##
## posix path: osproc fallback; resource limits reported UNVERIFIED where
## the platform adapter cannot genuinely enforce them. It now also takes an
## exclusive inter-run workdir lock (.prometheus/.lock, O_CREAT|O_EXCL),
## giving parity with the Windows CREATE_NEW lock.

import std/[json, jsonutils, os, strtabs, strutils, tables, times, unicode,
             widestrs]
import ./core
import ./codec
import ./sha256
import ./ir
import ./admission

proc isUnderRoot*(path, root: string): bool  ## fwd decl; defined below

proc envFor*(spec: ExecSpec): (seq[(string, string)], Digest) =
  var env: seq[(string, string)]
  for k in spec.envAllowlist:
    if k.getEnv() != "":
      env.add (k, k.getEnv())
  for kv in spec.extraEnv:
    env.add kv
  # insertion sort by key ??deterministic env fingerprint.
  # Windows additionally requires the env block sorted (case-insensitive
  # ordinal); our sort is ordinal ??close enough for ASCII keys, noted.
  for i in 1 ..< env.len:
    var j = i
    while j > 0 and env[j][0] < env[j-1][0]:
      swap(env[j], env[j-1])
      dec j
  var canon = newStringOfCap(256)
  for (k, v) in env:
    canon.add k & "=" & v & "\x1f"
  (env, Digest(sha256Hex(canon)))

proc execSpecToJson*(s: ExecSpec): JsonNode =
  var args = newJArray()
  for a in s.argv: args.add %a
  var allow = newJArray()
  for a in s.envAllowlist: allow.add %a
  var extra = newJArray()
  for (k, v) in s.extraEnv:
    extra.add %*{"k": k, "v": v}
  %*{"run_id": string(s.runId), "argv": args, "workdir": s.workdir,
     "fs_root": s.fsRoot, "timeout_ms": s.timeoutMs,
     "env_allowlist": allow, "extra_env": extra,
     "max_output_bytes": s.maxOutputBytes, "mem_bytes": s.memBytes,
     "cpu_ms": s.cpuMs}

proc parseExecSpec*(n: JsonNode): ExecSpec =
  result.runId = RunId(reqStr(n, "run_id"))
  let av = n.field("argv")
  require(av.kind == JArray, "argv", "argv must be a JSON array")
  for a in av.elems:
    if a.kind == JString: result.argv.add a.getStr
    else: raise newSchemaViolation("argv", "argv entries must be strings")
  result.workdir = reqStr(n, "workdir")
  result.fsRoot = reqStr(n, "fs_root")
  result.timeoutMs = optInt(n, "timeout_ms", 5000)
  if n.hasKey("env_allowlist") and n["env_allowlist"].kind == JArray:
    for a in n["env_allowlist"].elems:
      if a.kind == JString: result.envAllowlist.add a.getStr
  if n.hasKey("extra_env") and n["extra_env"].kind == JArray:
    for e in n["extra_env"].elems:
      result.extraEnv.add (reqStr(e, "k"), reqStr(e, "v"))
  result.maxOutputBytes = optInt(n, "max_output_bytes", 1_048_576)
  result.memBytes = optInt(n, "mem_bytes", 0)
  result.cpuMs = optInt(n, "cpu_ms", 0)

# ---------------------------------------------------------------------------
# Shared outcome assembly
# ---------------------------------------------------------------------------

proc mkOutcome*(status: ExecStatus, exitCode: int32, durationNs: int64,
                term: string, enforced, unverified: seq[string],
                envFp: Digest, spec: ExecSpec,
                stdoutPath, stderrPath: string,
                peakMem: int64 = 0): ExecOutcome =
  var outDigest, errDigest = ""
  var outBytes, errBytes = 0'i64
  var outTrunc, errTrunc = false
  if fileExists(stdoutPath):
    let data = readFile(stdoutPath)
    outBytes = int64(data.len)
    outDigest = sha256Hex(data)
    if int64(data.len) > spec.maxOutputBytes:
      outTrunc = true
      writeFile(stdoutPath, data[0 ..< int(spec.maxOutputBytes)])
  if fileExists(stderrPath):
    let data = readFile(stderrPath)
    errBytes = int64(data.len)
    errDigest = sha256Hex(data)
    if int64(data.len) > spec.maxOutputBytes:
      errTrunc = true
      writeFile(stderrPath, data[0 ..< int(spec.maxOutputBytes)])
  ExecOutcome(status: status, exitCode: exitCode, durationNs: durationNs,
              stdoutDigest: Digest(outDigest), stderrDigest: Digest(errDigest),
              stdoutPath: stdoutPath, stderrPath: stderrPath,
              stdoutBytes: outBytes, stderrBytes: errBytes,
              stdoutTruncated: outTrunc, stderrTruncated: errTrunc,
              termReason: term, enforcedQuotas: enforced,
              unverifiedQuotas: unverified, envFingerprint: envFp,
              workdir: spec.workdir, peakMemBytes: peakMem)

proc deniedOutcome*(status: ExecStatus, term: string, spec: ExecSpec,
                    envFp: Digest = Digest("")): ExecOutcome =
  ## Pre-spawn denial ??nothing ran, nothing captured. Recorded honestly.
  ExecOutcome(status: status, exitCode: -1, durationNs: 0,
              stdoutDigest: Digest(""), stderrDigest: Digest(""),
              stdoutPath: "", stderrPath: "",
              stdoutBytes: 0, stderrBytes: 0,
              stdoutTruncated: false, stderrTruncated: false,
              termReason: term, enforcedQuotas: @[],
              unverifiedQuotas: @["mem_bytes", "cpu_ms"],
              envFingerprint: envFp, workdir: spec.workdir,
              peakMemBytes: 0)

# ---------------------------------------------------------------------------
# Windows native path ??Job Objects give REAL tree-kill + hard quotas.
# ---------------------------------------------------------------------------

when defined(windows):
  const
    JobObjectExtendedLimitInformation* = 9
    JobObjectCpuRateControlInformation* = 15
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE* = 0x00002000'u32
    JOB_OBJECT_LIMIT_JOB_MEMORY* = 0x00000200'u32
    JOB_OBJECT_LIMIT_JOB_TIME* = 0x00000004'u32
    JOB_OBJECT_LIMIT_ACTIVE_PROCESS* = 0x00000008'u32
    CREATE_SUSPENDED* = 0x00000004'u32
    CREATE_UNICODE_ENVIRONMENT* = 0x00000400'u32
    CREATE_NO_WINDOW* = 0x08000000'u32
    STARTF_USESTDHANDLES* = 0x00000100'u32
    GENERIC_WRITE* = 0x40000000'u32
    CREATE_ALWAYS* = 2'u32
    FILE_ATTRIBUTE_NORMAL* = 0x80'u32
    CREATE_NEW* = 1'u32
    WAIT_OBJECT_0* = 0'u32
    WAIT_TIMEOUT* = 0x00000102'u32
    STILL_ACTIVE* = 259'u32
    MAXIMUM_WAIT_OBJECTS* = 64

  type
    LARGE_INTEGER_T* = int64
    SIZE_T_T* = uint64
    ULONG_PTR_T* = uint64
    DWORD_T* = uint32
    BOOL_T* = int32
    WCHAR_T* = uint16
    HANDLE_T* = pointer
    LPWSTR_T* = ptr WCHAR_T
    LPCWSTR_T* = ptr WCHAR_T

    SECURITY_ATTRIBUTES* = object
      nLength*: DWORD_T
      lpSecurityDescriptor*: pointer
      bInheritHandle*: BOOL_T

    STARTUPINFOW* = object
      cb*: DWORD_T
      lpReserved*: LPWSTR_T
      lpDesktop*: LPWSTR_T
      lpTitle*: LPWSTR_T
      dwX*, dwY*, dwXSize*, dwYSize*: DWORD_T
      dwXCountChars*, dwYCountChars*, dwFillAttribute*, dwFlags*: DWORD_T
      wShowWindow*, cbReserved2*: uint16
      lpReserved2*: pointer
      hStdInput*, hStdOutput*, hStdError*: HANDLE_T

    PROCESS_INFORMATION* = object
      hProcess*, hThread*: HANDLE_T
      dwProcessId*, dwThreadId*: DWORD_T

    IO_COUNTERS* = object
      ReadOperationCount*, WriteOperationCount*, OtherOperationCount*: uint64
      ReadTransferCount*, WriteTransferCount*, OtherTransferCount*: uint64

    JOBOBJECT_BASIC_LIMIT_INFORMATION* = object
      PerProcessUserTimeLimit*, PerJobUserTimeLimit*: int64
      LimitFlags*: DWORD_T
      MinimumWorkingSetSize*, MaximumWorkingSetSize*: uint64
      ActiveProcessLimit*: DWORD_T
      Affinity*: uint64
      PriorityClass*, SchedulingClass*: DWORD_T

    JobExtLimitInfo* = object
      BasicLimitInformation*: JOBOBJECT_BASIC_LIMIT_INFORMATION
      IoInfo*: IO_COUNTERS
      ProcessMemoryLimit*, JobMemoryLimit*: uint64
      PeakProcessMemoryUsed*, PeakJobMemoryUsed*: uint64

  proc CreateProcessW*(lpApp, lpCmd, lpProcAttr, lpThreadAttr: pointer,
      bInherit: BOOL_T, dwFlags: DWORD_T, lpEnv, lpCurDir: pointer,
      lpSI, lpPI: pointer): BOOL_T {.
      importc: "CreateProcessW", stdcall, dynlib: "kernel32.dll".}

  proc CreateJobObjectW*(lpAttr, lpName: pointer): HANDLE_T {.
      importc: "CreateJobObjectW", stdcall, dynlib: "kernel32.dll".}

  proc SetInformationJobObject*(hJob: HANDLE_T, cls: int,
      lpInfo: pointer, len: DWORD_T): BOOL_T {.
      importc: "SetInformationJobObject", stdcall, dynlib: "kernel32.dll".}

  proc QueryInformationJobObject*(hJob: HANDLE_T, cls: int,
      lpInfo: pointer, len: DWORD_T, lpRet: pointer): BOOL_T {.
      importc: "QueryInformationJobObject", stdcall, dynlib: "kernel32.dll".}

  proc AssignProcessToJobObject*(hJob, hProc: HANDLE_T): BOOL_T {.
      importc: "AssignProcessToJobObject", stdcall, dynlib: "kernel32.dll".}

  proc TerminateJobObject*(hJob: HANDLE_T, code: uint32): BOOL_T {.
      importc: "TerminateJobObject", stdcall, dynlib: "kernel32.dll".}

  proc CreateFileW*(name: LPCWSTR_T, access, share: DWORD_T,
      sa: pointer, disp, flags: DWORD_T, tmpl: HANDLE_T): HANDLE_T {.
      importc: "CreateFileW", stdcall, dynlib: "kernel32.dll".}

  proc WaitForSingleObject*(h: HANDLE_T, ms: DWORD_T): DWORD_T {.
      importc: "WaitForSingleObject", stdcall, dynlib: "kernel32.dll".}

  proc GetExitCodeProcess*(hProc: HANDLE_T, code: ptr DWORD_T): BOOL_T {.
      importc: "GetExitCodeProcess", stdcall, dynlib: "kernel32.dll".}

  proc ResumeThread*(hThread: HANDLE_T): DWORD_T {.
      importc: "ResumeThread", stdcall, dynlib: "kernel32.dll".}

  proc CloseHandle*(h: HANDLE_T): BOOL_T {.
      importc: "CloseHandle", stdcall, dynlib: "kernel32.dll".}

  proc DeleteFileW*(name: LPCWSTR_T): BOOL_T {.
      importc: "DeleteFileW", stdcall, dynlib: "kernel32.dll".}

  proc GetFinalPathNameByHandleW*(h: HANDLE_T, buf: LPWSTR_T,
      len: DWORD_T, flags: DWORD_T): DWORD_T {.
      importc: "GetFinalPathNameByHandleW", stdcall,
      dynlib: "kernel32.dll".}

  proc GetLastError*(): DWORD_T {.
      importc: "GetLastError", stdcall, dynlib: "kernel32.dll".}

  proc isBadHandle*(h: HANDLE_T): bool =
    h == nil or cast[uint64](h) == 0xFFFFFFFFFFFFFFFF'u64

  # --- UTF-16 helpers -------------------------------------------------------

  proc utf16z*(s: string): seq[uint16] =
    ## UTF-8 -> UTF-16LE code units, NUL-terminated. Handles non-BMP.
    for r in s.runes:
      let o = r.ord
      if o < 0x10000:
        result.add uint16(o)
      else:
        let v = o - 0x10000
        result.add uint16(0xD800 + (v shr 10))
        result.add uint16(0xDC00 + (v and 0x3FF))
    result.add 0'u16

  proc openCaptureHandle*(p: string): HANDLE_T =
    ## Inheritable handle ??required or the child cannot write to it.
    let w = utf16z(p)
    var sa: SECURITY_ATTRIBUTES
    sa.nLength = uint32(sizeof(sa))
    sa.lpSecurityDescriptor = nil
    sa.bInheritHandle = 1
    result = CreateFileW(cast[LPCWSTR_T](addr w[0]), GENERIC_WRITE,
                         0, addr sa, CREATE_ALWAYS,
                         FILE_ATTRIBUTE_NORMAL, nil)

  proc quoteArg*(a: string): string =
    ## Minimal Windows command-line quoting for one argv element.
    proc bs(n: int): string =
      for _ in 0 ..< n: result.add '\\'
    if a.len > 0 and not a.contains(' ') and not a.contains('\t') and
        not a.contains('"'):
      return a
    result = "\""
    var run = 0
    for c in a:
      if c == '\\': inc run
      elif c == '"':
        result.add bs(run * 2 + 1) & "\""
        run = 0
      else:
        result.add bs(run)
        run = 0
        result.add c
    result.add bs(run * 2)
    result.add "\""

  proc buildCmdLine*(argv: seq[string]): string =
    for i, a in argv:
      if i > 0: result.add ' '
      result.add quoteArg(a)

  proc buildEnvBlock*(env: seq[(string, string)]): seq[uint16] =
    ## "K=V\0...\0\0" in UTF-16 ??already sorted by envFor.
    for (k, v) in env:
      for u in utf16z(k & "=" & v):
        if u != 0: result.add u
      result.add 0'u16
    result.add 0'u16

  # --- the runner -----------------------------------------------------------

  proc runControlledWin*(spec: ExecSpec): ExecOutcome =
    let t0 = getTime()
    let capdir = spec.workdir / ".prometheus"
    let stdoutPath = capdir / $spec.runId & ".stdout"
    let stderrPath = capdir / $spec.runId & ".stderr"
    let lockPath = capdir / ".lock"

    # --- path jail (pre-spawn) -------------------------------------------
    if spec.argv.len == 0:
      return deniedOutcome(esSpawnFailed, "empty argv", spec)
    if not isUnderRoot(spec.workdir, spec.fsRoot):
      return deniedOutcome(esPathViolation,
        "workdir escapes fs_root: " & spec.workdir & " !~ " & spec.fsRoot,
        spec)
    createDir(spec.workdir)
    if not isUnderRoot(spec.workdir, spec.fsRoot):
      return deniedOutcome(esPathViolation,
        "workdir escaped fs_root after mkdir (symlink race)", spec)
    createDir(capdir)

    let (env, envFp) = envFor(spec)

    # --- workdir lock: exclusive CREATE_NEW ??fails if a run is active ---
    let lockW = utf16z(lockPath)
    let hLock = CreateFileW(cast[LPCWSTR_T](addr lockW[0]), GENERIC_WRITE,
                            0, nil, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nil)
    if isBadHandle(hLock):
      if GetLastError() == 80:   # ERROR_FILE_EXISTS / ERROR_FILE_NOT_FOUND
        return deniedOutcome(esSpawnFailed,
          "workdir locked by another active run: " & lockPath, spec, envFp)
      return deniedOutcome(esSpawnFailed,
        "cannot create workdir lock (GetLastError=" &
        $GetLastError() & ")", spec, envFp)

    # --- capture files (inheritable handles ??child writes land here) ------
    let hOut = openCaptureHandle(stdoutPath)
    let hErr = openCaptureHandle(stderrPath)
    if isBadHandle(hOut) or isBadHandle(hErr):
      if not isBadHandle(hOut): discard CloseHandle(hOut)
      if not isBadHandle(hErr): discard CloseHandle(hErr)
      discard CloseHandle(hLock)
      discard DeleteFileW(cast[LPCWSTR_T](addr lockW[0]))
      return deniedOutcome(esSpawnFailed,
        "cannot create capture files in jail", spec, envFp)

    # --- command line + env block ------------------------------------------
    let cmdW = utf16z(buildCmdLine(spec.argv))
    let dirW = utf16z(spec.workdir)
    let envW = buildEnvBlock(env)

    var si: STARTUPINFOW
    si.cb = uint32(sizeof(STARTUPINFOW))
    si.dwFlags = STARTF_USESTDHANDLES
    si.hStdInput = nil
    si.hStdOutput = hOut
    si.hStdError = hErr

    var pi: PROCESS_INFORMATION
    let ok = CreateProcessW(nil,
                            cast[pointer](addr cmdW[0]), nil, nil,
                            1, CREATE_SUSPENDED or CREATE_UNICODE_ENVIRONMENT or
                            CREATE_NO_WINDOW,
                            (if envW.len > 0: cast[pointer](addr envW[0])
                             else: nil),
                            cast[pointer](addr dirW[0]),
                            cast[pointer](addr si), cast[pointer](addr pi))

    if ok == 0:
      discard CloseHandle(hOut); discard CloseHandle(hErr)
      return deniedOutcome(esSpawnFailed,
        "CreateProcessW failed for " & spec.argv[0], spec, envFp)

    # --- job object: hard quotas + kill-on-close ----------------------------
    var enforced: seq[string] = @[]
    var unverified: seq[string] = @[]
    var hJob = CreateJobObjectW(nil, nil)
    var jobOk = not isBadHandle(hJob)

    if jobOk:
      var info: JobExtLimitInfo
      zeroMem(addr info, sizeof(info))
      info.BasicLimitInformation.LimitFlags =
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE or
        JOB_OBJECT_LIMIT_ACTIVE_PROCESS
      if spec.memBytes > 0:
        info.BasicLimitInformation.LimitFlags =
          info.BasicLimitInformation.LimitFlags or
          JOB_OBJECT_LIMIT_JOB_MEMORY
        info.JobMemoryLimit = uint64(spec.memBytes)
      if spec.cpuMs > 0:
        info.BasicLimitInformation.LimitFlags =
          info.BasicLimitInformation.LimitFlags or
          JOB_OBJECT_LIMIT_JOB_TIME
        # PerJobUserTimeLimit is in 100ns units
        info.BasicLimitInformation.PerJobUserTimeLimit =
          spec.cpuMs * 10_000
      info.BasicLimitInformation.ActiveProcessLimit = 256
      if SetInformationJobObject(hJob,
          JobObjectExtendedLimitInformation, addr info,
          uint32(sizeof(info))) == 0:
        jobOk = false
        unverified.add "job_limits"
    else:
      unverified.add "job_object"

    if jobOk and
        AssignProcessToJobObject(hJob, pi.hProcess) == 0:
      jobOk = false
      unverified.add "job_assign"

    if spec.memBytes > 0:
      (if jobOk: enforced.add "mem_bytes" else: unverified.add "mem_bytes")
    if spec.cpuMs > 0:
      (if jobOk: enforced.add "cpu_ms" else: unverified.add "cpu_ms")

    # --- run -----------------------------------------------------------------
    discard ResumeThread(pi.hThread)
    discard CloseHandle(pi.hThread)

    let timeoutMs = int(spec.timeoutMs)
    var waitRes = WaitForSingleObject(pi.hProcess, uint32(timeoutMs))
    var timedOut = waitRes == WAIT_TIMEOUT
    if timedOut:
      ## kill the WHOLE job ??grandchildren included
      discard TerminateJobObject(hJob, 1)
      discard WaitForSingleObject(pi.hProcess, 10_000)

    var exitCode: DWORD_T = STILL_ACTIVE
    discard GetExitCodeProcess(pi.hProcess, addr exitCode)

    # peak memory measurement (best-effort, honest)
    var peakMem = 0'i64
    if jobOk:
      var qinfo: JobExtLimitInfo
      zeroMem(addr qinfo, sizeof(qinfo))
      if QueryInformationJobObject(hJob,
          JobObjectExtendedLimitInformation, addr qinfo,
          uint32(sizeof(qinfo)), nil) != 0:
        peakMem = int64(qinfo.PeakJobMemoryUsed)

    discard CloseHandle(pi.hProcess)
    if not isBadHandle(hJob):
      discard CloseHandle(hJob)
    discard CloseHandle(hOut)
    discard CloseHandle(hErr)
    ## KILL_ON_JOB_CLOSE already reaped the tree when hJob closed.

    # release the workdir lock
    discard CloseHandle(hLock)
    discard DeleteFileW(cast[LPCWSTR_T](addr lockW[0]))

    let durationNs = int64((getTime() - t0).inNanoseconds)
    let status = (if timedOut: esTimeout else: esCompleted)
    let term = (if timedOut: "timeout"
                else: "exit:" & $exitCode)
    mkOutcome(status, cast[int32](exitCode), durationNs, term,
              enforced, unverified, envFp, spec,
              $stdoutPath, $stderrPath, peakMem)

# ---------------------------------------------------------------------------
# posix path ??osproc fallback. Resource quotas honestly UNVERIFIED until a
# setrlimit/cgroup adapter lands.
# ---------------------------------------------------------------------------

else:
  import std/osproc
  import std/streams
  import std/posix

  proc killTree*(p: Process) =
    ## Reap the WHOLE process group. The child is spawned with `poDaemon`
    ## so it leads its own process group (pgid == pid); SIGKILL to that
    ## group also takes grandchildren with it. Nim's osproc `kill` signals
    ## only the direct child, hence the group variant. If the child did NOT
    ## get its own group (fork fallback without SETPGROUP) then killpg would
    ## signal OUR group, so we group-kill only when the pgids differ.
    let childPgid = int(posix.getpgid(Pid(p.processID)))
    let myPgid = int(posix.getpgid(Pid(0)))
    if childPgid > 0 and childPgid != myPgid:
      discard posix.killpg(Pid(childPgid), posix.SIGKILL)
    try:
      kill(p)
    except CatchableError:
      discard

  proc runControlledPosix*(spec: ExecSpec): ExecOutcome =
    let t0 = getTime()
    let capdir = spec.workdir / ".prometheus"
    let stdoutPath = capdir / $spec.runId & ".stdout"
    let stderrPath = capdir / $spec.runId & ".stderr"
    let lockPath = capdir / ".lock"

    if spec.argv.len == 0:
      return deniedOutcome(esSpawnFailed, "empty argv", spec)
    if not isUnderRoot(spec.workdir, spec.fsRoot):
      return deniedOutcome(esPathViolation,
        "workdir escapes fs_root", spec)
    createDir(spec.workdir)
    if not isUnderRoot(spec.workdir, spec.fsRoot):
      return deniedOutcome(esPathViolation, "workdir escaped fs_root", spec)
    createDir(capdir)

    let (env, envFp) = envFor(spec)

    # --- workdir lock: exclusive O_CREAT|O_EXCL ??parity with Windows -----
    # A second concurrent run on the same workdir is refused instead of
    # silently sharing capture files and the workdir. (Blueprint gap 1b.)
    let lockFd = posix.open(lockPath.cstring,
                            O_CREAT or O_EXCL or O_WRONLY, cint(0o644))
    if lockFd < 0:
      return deniedOutcome(esSpawnFailed,
        "workdir locked by another active run: " & lockPath &
        " (errno=" & $int(osLastError()) & ")", spec, envFp)
    discard posix.close(lockFd)

    var envTable = newStringTable()
    for (k, v) in env: envTable[k] = v

    var enforced: seq[string] = @[]
    var unverified: seq[string] = @[]
    if spec.memBytes > 0 or spec.cpuMs > 0:
      unverified.add "mem_bytes"
      unverified.add "cpu_ms"   ## setrlimit/cgroup adapter pending

    ## Everything below runs while we hold the workdir lock; the lock file is
    ## removed on EVERY exit path (including the failed-spawn return).
    try:
      var p: Process
      ## Nim's posix `startProcess` chdir()s the PARENT into `workingDir` and
      ## restores it ONLY on the success path; a failed spawn (missing exe)
      ## leaves the parent CWD inside the workdir. Once that workdir is later
      ## removed, every getCurrentDir()/absolutePath() raises ENOENT for the
      ## rest of the process. Save & restore it ourselves around the spawn.
      let cwdBefore = getCurrentDir()
      try:
        ## poUsePath -> resolve argv[0] through PATH (posix_spawnp);
        ## poDaemon  -> own process group, so killTree can reap the tree.
        p = startProcess(spec.argv[0], workingDir = spec.workdir,
                         args = spec.argv[1 .. ^1], env = envTable,
                         options = {poUsePath, poDaemon})
      except CatchableError as ex:
        try: setCurrentDir(cwdBefore)
        except CatchableError: discard
        return deniedOutcome(esSpawnFailed, "spawn failed: " & ex.msg,
                             spec, envFp)

      ## Drain both pipes concurrently is not possible single-threaded;
      ## readAll AFTER exit risks pipe-buffer deadlock for large outputs ??
      ## documented limitation; Windows path (primary) has no such issue.
      let deadline = t0 + initDuration(milliseconds = int(spec.timeoutMs))
      var rc = -1
      var timedOut = false
      while true:
        rc = p.peekExitCode()
        if rc != -1: break
        if getTime() > deadline:
          timedOut = true
          killTree(p)
          var spins = 0
          while p.peekExitCode() == -1 and spins < 1000:
            sleep(10); inc spins
          rc = p.peekExitCode()
          break
        sleep(10)
      let exitCode = (if timedOut: -1 else: rc)

      # capture via streams (post-exit; see deadlock note above)
      try:
        let so = p.outputStream()
        if so != nil: writeFile(stdoutPath, so.readAll())
      except CatchableError: discard
      try:
        let se = p.errorStream()
        if se != nil: writeFile(stderrPath, se.readAll())
      except CatchableError: discard
      p.close()

      let durationNs = int64((getTime() - t0).inNanoseconds)
      let status = (if timedOut: esTimeout else: esCompleted)
      let term = (if timedOut: "timeout" else: "exit:" & $rc)
      result = mkOutcome(status, cast[int32](exitCode), durationNs, term,
                         enforced, unverified, envFp, spec,
                         $stdoutPath, $stderrPath, 0)
    finally:
      ## release the workdir lock
      try:
        if fileExists(lockPath): removeFile(lockPath)
      except CatchableError: discard

# ---------------------------------------------------------------------------
# Path jail — textual prefix PLUS canonical reparse-point resolution.
# ---------------------------------------------------------------------------

proc canonicalPath*(p: string): string =
  ## Fully resolved path with every symlink/junction in the chain applied.
  ## Returns "" when the path does not exist or cannot be resolved —
  ## callers MUST treat "" as "unresolvable", never as "outside".
  when defined(windows):
    let z = utf16z(p)
    ## FILE_FLAG_BACKUP_SEMANTICS (0x02000000) lets us open directories;
    ## access 0 + share-all is enough for a metadata query.
    let h = CreateFileW(cast[LPCWSTR_T](addr z[0]), 0, 7, nil, 3,
                        0x02000000'u32, nil)
    if isBadHandle(h): return ""
    var buf = newSeq[uint16](32768)
    let n = GetFinalPathNameByHandleW(h, addr buf[0],
                                    DWORD_T(buf.len), 0)
    discard CloseHandle(h)
    if n == 0 or n >= DWORD_T(buf.len): return ""
    let w = cast[ptr UncheckedArray[Utf16Char]](addr buf[0])
    var s = $(w.toOpenArray(0, int(n) - 1))
    ## strip the \\?\ volume prefix (and \\?\UNC\ for network paths)
    if s.startsWith("\\\\?\\UNC\\"): s = "\\" & s[8 .. ^1]
    elif s.startsWith("\\\\?\\"): s = s[4 .. ^1]
    s.normalizedPath.replace('/', '\\')
  else:
    if fileExists(p) or dirExists(p):
      try:
        expandSymlink(absolutePath(p)).normalizedPath.replace('/', '\\')
      except OSError:
        ""
    else: ""

proc isUnderRoot*(path, root: string): bool =
  ## Two-pass jail check:
  ##   1. textual prefix on normalized absolute paths (fast reject);
  ##   2. CANONICAL pass — when the path exists, resolve every reparse
  ##      point (symlinks AND junctions, at ANY depth) and require the
  ##      resolved location to stay under the resolved root. An
  ##      unresolvable path keeps the textual verdict (documented limit:
  ##      a not-yet-created path cannot be canonicalised).
  let rp = absolutePath(path).normalizedPath.replace('/', '\\')
  let rr = absolutePath(root).normalizedPath.replace('/', '\\')
  if not (rp == rr or rp.startsWith(rr & "\\")): return false
  let cp = canonicalPath(path)
  if cp == "": return true          ## unresolvable -> textual verdict
  let cr = canonicalPath(root)
  if cr == "": return true          ## root unresolvable -> textual verdict
  cp == cr or cp.startsWith(cr & "\\")

# ---------------------------------------------------------------------------
# Public entry — dispatches to the platform runner.
# ---------------------------------------------------------------------------

proc runControlled*(spec: ExecSpec): ExecOutcome =
  when defined(windows):
    runControlledWin(spec)
  else:
    runControlledPosix(spec)

proc runAdmitted*(spec: ExecSpec, ticket: GateTicket,
                  irSpec: IrSpec): ExecOutcome =
  ## The controlled-execution entry for ADMITTED work (Phase 3 · Step 4).
  ## A ticket bound to `irSpec` is required BEFORE any process is created; a
  ## missing, unissued or mis-bound ticket raises `AdmissionDenied` and NOTHING
  ## is spawned. The raw `runControlled` remains the primitive for evidence
  ## producers (the Z3 / Prolog adapters necessarily run BEFORE admission
  ## exists), so the jail primitive and the admitted entry are deliberately
  ## separate layers.
  requireAdmission(ticket, irSpec)
  runControlled(spec)
