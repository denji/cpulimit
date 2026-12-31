# Security

## Reporting a vulnerability

Use GitHub's private reporting: the **Report a vulnerability** button on the
[Security tab](https://github.com/denji/cpulimit/security/advisories/new). Please do not open a
public issue for a vulnerability. Only the latest release receives fixes.

## Trust model

cpulimit is an ordinary program. It is installed `0755` and is not meant to be setuid or
setgid. It acts with the credentials of the user who runs it, and the kernel decides which
processes that user may signal.

- **Target.** `-p`, `-e` and `COMMAND` select what is limited. A user can only limit processes
  they could already stop with `kill -STOP`. A process that cpulimit is not permitted to signal
  is refused at once; process 1 is never a target.
- **Command mode.** `cpulimit [options] COMMAND [ARGS]` starts `COMMAND` with `execvp()`, that
  is, as the caller, with the caller's environment and `PATH`. There is no shell: arguments are
  passed as an argument vector and are not interpreted. Running a command the caller chose is
  the purpose of the mode, so a static analyser reports it as an uncontrolled process operation
  (CodeQL `cpp/uncontrolled-process-operation`). It would become a vulnerability only if a
  program with more privilege than the user ran cpulimit on the user's behalf and passed on
  `COMMAND`, its arguments or `PATH` unchecked. Such a wrapper must validate them itself,
  use an absolute path and a controlled environment, and drop privileges first.
- **Lock files.** One limiter per target is enforced with a lock file in a private directory
  (`$XDG_RUNTIME_DIR/cpulimit`, else `/tmp/cpulimit-<uid>`). The directory is opened once
  without following symbolic links and checked through that descriptor: it must be a directory,
  owned by the effective user and not writable by group or others. The lock file is created
  relative to it. `XDG_RUNTIME_DIR` is used only when it is an absolute path to a directory that
  passes the same check, and it is ignored when the real and effective user differ, so a
  privileged cpulimit does not take a location from the environment of the user who started it.
  CodeQL reports the environment variable as the source of a tainted path
  (`cpp/path-injection`); the checks above are what limit the flow.

## Build structure

`src/platform/iterator.c` includes exactly one of `src/platform/<os>/iterator.c`, chosen by the
preprocessor. The files below `<os>/` are never compiled on their own. A static analyser flags
the inclusion of a `.c` file (CodeQL `cpp/include-non-header`); it is a style rule, not a
security issue.
