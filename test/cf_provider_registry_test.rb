# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/cf_provider_registry"

class CfProviderRegistryTest < Minitest::Test
  def test_ships_openai_elevenlabs_and_gemini
    assert_equal %w[openai elevenlabs gemini], CfProviderRegistry.names
  end

  def test_every_provider_has_a_hidden_key_file_and_a_validation_request
    CfProviderRegistry.all.each do |provider|
      assert provider.key_file.start_with?("."), provider.name
      assert_equal "GET", provider.validate["method"], provider.name
      assert provider.validate["url"].start_with?("https://"), provider.name
      refute_empty provider.ignored_env, provider.name
    end
  end

  def test_key_shapes_match_their_own_provider_only
    samples = {
      "openai" => "sk-proj-#{'a' * 40}",
      "elevenlabs" => "sk_#{'0f' * 24}",
      "gemini" => "AIza#{'B' * 35}"
    }
    CfProviderRegistry.key_shape_regexes.each do |provider, regex|
      samples.each do |name, sample|
        assert_equal name == provider.name, regex.match?("key: #{sample}"), "#{provider.name} vs #{name}"
      end
    end
  end

  def gemini_regex = CfProviderRegistry.fetch("gemini").key_regex

  def test_gemini_auth_key_shapes_match_in_full
    base = "AQ." + "Ab" + ("x9_-." * 12)
    [ base, base + "-", base + ".", "AIza" + ("A" * 35) ].each do |s|
      assert_equal s, gemini_regex.match("key: #{s}")[0]
    end
  end

  def test_gemini_auth_key_length_bounds
    [ 40, 100 ].each { |n| assert_equal "AQ." + ("a" * n), gemini_regex.match("AQ." + ("a" * n))[0] }
    [ 39, 101 ].each { |n| refute gemini_regex.match?("AQ." + ("a" * n)), n.to_s }
    assert_equal "AQ." + ("a" * 100), gemini_regex.match("AQ." + ("a" * 100) + ".")[0][0, 103]
    assert gemini_regex.match?("AQ." + ("a" * 100) + "-")
  end

  def test_gemini_negatives
    [ "", "   ", "sk-proj-#{'a' * 40}", "AQ.short", "set the AQ. prefix",
      "123e4567-e89b-12d3-a456-426614174000", "eyJhbGc" + ("x" * 20) + "AQ." + ("y" * 50) ].each do |s|
      refute gemini_regex.match?(s), s
    end
  end

  def test_short_sk_mentions_do_not_match
    CfProviderRegistry.key_shape_regexes.each do |_provider, regex|
      refute regex.match?("use the sk- prefix, like sk-abc"), regex.source
    end
  end

  def test_fetch_rejects_an_unknown_provider
    assert_raises(CfProviderRegistry::UnknownProvider) { CfProviderRegistry.fetch("nope") }
  end

  def test_global_ignored_env_names_the_old_pointer
    assert_includes CfProviderRegistry.global_ignored_env, "CF_SECRETS_ENV"
  end
end
