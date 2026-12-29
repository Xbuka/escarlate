defmodule Hugo.SecretsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  defp tmp(prefix),
    do: Path.join(System.tmp_dir!(), "#{prefix}-#{System.unique_integer([:positive])}")

  # Captures original process-global env so each test can touch it safely and
  # restore it afterwards. Tests run async: false, so serial access is fine.
  defp capture_env do
    %{
      openai_key: System.get_env("OPENAI_API_KEY"),
      keychain_cmd: System.get_env("CAVACO_KEYCHAIN_CMD"),
      pi_auth_path: System.get_env("CAVACO_PI_AUTH_PATH"),
      opencode_auth_path: System.get_env("CAVACO_OPENCODE_AUTH_PATH")
    }
  end

  defp restore_env(%{openai_key: nil} = env) do
    System.delete_env("OPENAI_API_KEY")
    restore_env(Map.delete(env, :openai_key))
  end

  defp restore_env(%{openai_key: value} = env) do
    System.put_env("OPENAI_API_KEY", value)
    restore_env(Map.delete(env, :openai_key))
  end

  defp restore_env(%{keychain_cmd: nil} = env) do
    System.delete_env("CAVACO_KEYCHAIN_CMD")
    restore_env(Map.delete(env, :keychain_cmd))
  end

  defp restore_env(%{keychain_cmd: value} = env) do
    System.put_env("CAVACO_KEYCHAIN_CMD", value)
    restore_env(Map.delete(env, :keychain_cmd))
  end

  defp restore_env(%{pi_auth_path: nil} = env) do
    System.delete_env("CAVACO_PI_AUTH_PATH")
    restore_env(Map.delete(env, :pi_auth_path))
  end

  defp restore_env(%{pi_auth_path: value} = env) do
    System.put_env("CAVACO_PI_AUTH_PATH", value)
    restore_env(Map.delete(env, :pi_auth_path))
  end

  defp restore_env(%{opencode_auth_path: nil} = env) do
    System.delete_env("CAVACO_OPENCODE_AUTH_PATH")
    restore_env(Map.delete(env, :opencode_auth_path))
  end

  defp restore_env(%{opencode_auth_path: value} = env) do
    System.put_env("CAVACO_OPENCODE_AUTH_PATH", value)
    restore_env(Map.delete(env, :opencode_auth_path))
  end

  defp restore_env(%{}), do: :ok

  describe "keychain argv" do
    test "passes -s <service> -w to the keychain command (not --service)" do
      spy = tmp("cavaco-keychain-argv")
      script = tmp("cavaco-fake-security")

      # Fake `security`: record its argv, then fail so resolution falls through,
      # but the argv itself is captured for the assertion.
      File.write!(script, "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"#{spy}\"\nexit 1\n")
      File.chmod!(script, 0o755)

      env = capture_env()
      System.delete_env("OPENAI_API_KEY")
      System.delete_env("CAVACO_KEYCHAIN_CMD")
      System.put_env("CAVACO_PI_AUTH_PATH", tmp("no-pi"))
      System.put_env("CAVACO_OPENCODE_AUTH_PATH", tmp("no-oc"))

      try do
        assert {:error, :no_key} =
                 Hugo.Secrets.resolve("openrouter",
                   api_key: nil,
                   keychain_cmd: String.split(script)
                 )

        assert File.read!(spy) == "-s openrouter_api_key -w\n"
      after
        File.rm(script)
        File.rm(spy)
        restore_env(env)
      end
    end
  end

  describe "resolve" do
    setup do
      key = "sk-test-1234567890"
      pi_auth = tmp("cavaco-pi")
      opencode_auth = tmp("cavaco-oc")
      script = tmp("cavaco-fake-security")

      File.write!(script, "#!/bin/sh\necho #{key}\n")
      File.chmod!(script, 0o755)

      env = capture_env()
      System.delete_env("OPENAI_API_KEY")
      System.put_env("CAVACO_PI_AUTH_PATH", pi_auth)
      System.put_env("CAVACO_OPENCODE_AUTH_PATH", opencode_auth)
      System.delete_env("CAVACO_KEYCHAIN_CMD")

      on_exit(fn -> restore_env(env) end)

      %{key: key, pi_auth: pi_auth, script: script}
    end

    test "resolves from the Pi auth file and logs the source without the key",
         %{key: key, pi_auth: pi_auth} do
      File.write!(pi_auth, JSON.encode!(%{"nvidia" => %{"type" => "api", "key" => key}}))

      log =
        capture_log(fn ->
          assert {:ok,
                  %{
                    key: ^key,
                    provider: "nvidia",
                    base_url: "https://integrate.api.nvidia.com/v1"
                  }} =
                   Hugo.Secrets.resolve("nvidia", api_key: nil)
        end)

      assert log =~ "pi-auth"
      refute log =~ key
    end

    test "resolves from the keychain when the command succeeds", %{key: key, script: script} do
      assert {:ok, %{key: ^key, provider: "nvidia"}} =
               Hugo.Secrets.resolve("nvidia",
                 api_key: nil,
                 keychain_cmd: String.split(script)
               )
    end
  end

  describe "redact/2" do
    test "replaces the exact key value with [REDACTED] regardless of shape" do
      key = "zz-ARBITRARY-SECRET-123456"
      text = "upstream error: key zz-ARBITRARY-SECRET-123456 expired"

      assert Hugo.Secrets.redact(text, key) == "upstream error: key [REDACTED] expired"
    end

    test "falls back to pattern redaction when key is nil" do
      text = "token sk-abcdef1234567890 found"
      assert Hugo.Secrets.redact(text, nil) =~ "<redacted>"
    end

    test "redacts a provider's masked echo of a key" do
      text = "Incorrect API key provided: nvapi-8i****AMtR. You can find your key"
      redacted = Hugo.Secrets.redact(text, "nvapi-not-the-same-key")

      refute redacted =~ "nvapi-8i"
      refute redacted =~ "AMtR"
      assert redacted =~ "Incorrect API key provided: <redacted>."
    end
  end

  describe "unsupported provider" do
    test "resolve returns {:error, {:unsupported_provider, name}} for opencode" do
      env = capture_env()
      System.delete_env("OPENAI_API_KEY")
      System.delete_env("CAVACO_KEYCHAIN_CMD")
      System.delete_env("CAVACO_PI_AUTH_PATH")
      System.delete_env("CAVACO_OPENCODE_AUTH_PATH")

      try do
        assert {:error, {:unsupported_provider, "opencode"}} =
                 Hugo.Secrets.resolve("opencode", api_key: nil)
      after
        restore_env(env)
      end
    end

    test "resolve_model returns unsupported provider error without a key" do
      env = capture_env()
      System.delete_env("OPENAI_API_KEY")

      try do
        assert {:error, {:unsupported_provider, "opencode"}} =
                 Hugo.Secrets.resolve_model("opencode/some-model")
      after
        restore_env(env)
      end
    end
  end

  defp with_local_env(base, fun) do
    saved = System.get_env("CAVACO_LOCAL_BASE_URL")
    put_or_delete("CAVACO_LOCAL_BASE_URL", base)

    try do
      fun.()
    after
      put_or_delete("CAVACO_LOCAL_BASE_URL", saved)
    end
  end

  defp put_or_delete(name, nil), do: System.delete_env(name)
  defp put_or_delete(name, value), do: System.put_env(name, value)

  describe "local provider" do
    test "defaults to the llm-homelab serve on loopback with a placeholder key" do
      with_local_env(nil, fn ->
        assert {:ok, %{key: "local", base_url: "http://127.0.0.1:8000/v1", model: "llmh"}} =
                 Hugo.Secrets.resolve_model("local/llmh")
      end)
    end

    test "never reads OPENAI_API_KEY for the local provider" do
      env = capture_env()
      System.put_env("OPENAI_API_KEY", "not-a-real-key")

      try do
        with_local_env("http://localhost:8011/v1/", fn ->
          assert {:ok, %{key: "local", base_url: "http://localhost:8011/v1"}} =
                   Hugo.Secrets.resolve("local")
        end)
      after
        restore_env(env)
      end
    end

    test "the refusal says which URL was refused" do
      assert {:error, message} = Hugo.Secrets.local_url_error("http://example.com/v1")
      assert message =~ "127.0.0.1 or localhost"
      assert message =~ "example.com"
    end

    test "refuses a base URL that is not loopback" do
      for url <- [
            "http://192.0.2.10:8000/v1",
            "https://127.0.0.1:8000/v1",
            "http://user@127.0.0.1:8000/v1",
            "http://example.com/v1"
          ] do
        with_local_env(url, fn ->
          assert {:error, {:local_base_url_not_loopback, ^url}} = Hugo.Secrets.resolve("local")
        end)
      end
    end
  end

  defp with_capoeira_env(hugo_url, capoeira_url, fun) do
    saved_hugo = System.get_env("HUGO_CAPOEIRA_BASE_URL")
    saved_cap = System.get_env("CAPOEIRA_BASE_URL")
    put_or_delete("HUGO_CAPOEIRA_BASE_URL", hugo_url)
    put_or_delete("CAPOEIRA_BASE_URL", capoeira_url)

    try do
      fun.()
    after
      put_or_delete("HUGO_CAPOEIRA_BASE_URL", saved_hugo)
      put_or_delete("CAPOEIRA_BASE_URL", saved_cap)
    end
  end

  describe "capoeira provider" do
    test "defaults to loopback port 8011 with nil key and zero marginal cost" do
      with_capoeira_env(nil, nil, fn ->
        assert {:ok,
                %{
                  key: nil,
                  base_url: "http://127.0.0.1:8011/v1",
                  model: "qwen4-35b-a3b",
                  provider: "capoeira",
                  marginal_cost_usd: +0.0
                }} = Hugo.Secrets.resolve_model("capoeira/qwen4-35b-a3b")
      end)
    end

    test "prefers HUGO_CAPOEIRA_BASE_URL over CAPOEIRA_BASE_URL and ignores API keys" do
      env = capture_env()
      System.put_env("OPENAI_API_KEY", "sk-should-not-be-read")

      try do
        with_capoeira_env("http://localhost:8011/v1/", "http://127.0.0.1:9999/v1", fn ->
          assert {:ok, %{key: nil, base_url: "http://localhost:8011/v1", provider: "capoeira"}} =
                   Hugo.Secrets.resolve("capoeira")
        end)

        with_capoeira_env(nil, "http://127.0.0.1:8012/v1/", fn ->
          assert {:ok, %{key: nil, base_url: "http://127.0.0.1:8012/v1", provider: "capoeira"}} =
                   Hugo.Secrets.resolve("capoeira")
        end)
      after
        restore_env(env)
      end
    end

    test "refuses non-loopback capoeira URLs fail-closed" do
      for url <- [
            "http://192.0.2.10:8011/v1",
            "https://127.0.0.1:8011/v1",
            "http://user@127.0.0.1:8011/v1",
            "http://example.com/v1"
          ] do
        with_capoeira_env(url, nil, fn ->
          assert {:error, {:local_base_url_not_loopback, ^url}} =
                   Hugo.Secrets.resolve("capoeira")
        end)
      end
    end

    test "bearer_header handles nil and empty keys safely" do
      assert Hugo.Secrets.bearer_header(nil) == ""
      assert Hugo.Secrets.bearer_header("") == ""
      assert Hugo.Secrets.bearer_header("tok-123") == "Authorization: Bearer tok-123"
    end
  end

  describe "openai frontier provider" do
    test "resolves openai model prefix with key from env" do
      env = capture_env()
      System.put_env("OPENAI_API_KEY", "sk-openai-test-123456")

      try do
        assert {:ok,
                %{
                  key: "sk-openai-test-123456",
                  base_url: "https://api.openai.com/v1",
                  model: "gpt-4o-mini",
                  provider: "openai"
                }} = Hugo.Secrets.resolve_model("openai/gpt-4o-mini")
      after
        restore_env(env)
      end
    end
  end
end
