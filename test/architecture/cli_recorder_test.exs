defmodule MedEx.CliRecorderTest do
  use ExUnit.Case, async: true

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join(System.tmp_dir!(), "medex-cli-" <> suffix)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{tmp_dir: dir}
  end

  test "source CLI records and verifies the bundled stereo trace", %{tmp_dir: dir} do
    output_dir = Path.join(dir, "capture")
    {out, status} = run([output_dir])

    assert status == 0, out
    assert out =~ "standalone_owner verified native_samples=64"
    assert File.regular?(Path.join(output_dir, "receipt.mej1"))
  end

  test "source CLI preserves an existing output directory", %{tmp_dir: dir} do
    evidence = Path.join(dir, "evidence")
    File.write!(evidence, "keep")
    {out, status} = run([dir])

    assert status != 0
    assert out =~ "output root must be new"
    assert File.ls!(dir) == ["evidence"]
    assert File.read!(evidence) == "keep"
  end

  defp run(args) do
    script = Path.expand("../../tools/cli_recorder.exs", __DIR__)

    System.cmd("mix", ["run", script | args],
      cd: Path.expand("../..", __DIR__),
      stderr_to_stdout: true
    )
  end
end
