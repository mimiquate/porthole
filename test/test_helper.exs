# Tests tagged :docker run the inspection script in Linux containers; they are
# skipped where Docker is not running.
docker? =
  System.find_executable("docker") != nil and
    match?({_, 0}, System.cmd("docker", ["info"], stderr_to_stdout: true))

ExUnit.start(capture_log: true, exclude: if(docker?, do: [], else: [:docker]))
