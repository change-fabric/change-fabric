require "minitest/autorun"

class UserTest < Minitest::Test
  def test_name
    assert_equal "a", "a"
  end
end
