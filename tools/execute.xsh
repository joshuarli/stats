##! Run one planned command and report its shell-style status.

## Run the plan with inherited streams. A launch failure is reported and
## becomes the shell-like status for a missing or unusable program.
export proc status(plan: Command) -> Result[Int, Error] {
  match process.run(plan) {
    Ok(done) => Ok(done.shell_code()?),
    Err(ProcessError.NotFound {..}) => {
      eprint "command not found"
      Ok(127)
    },
    Err(ProcessError.PermissionDenied {..}) => {
      eprint "permission denied"
      Ok(126)
    },
    Err(error) => {
      eprint $error.message
      Ok(1)
    },
  }
}
