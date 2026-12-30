# frozen_string_literal: true

require_relative "../test_helpers"
require_relative "#{File.expand_path('../../scripts', __dir__)}/plan_run"

# A saved plan in a temporary home, and the verbs the tests below run on it.
module PlanRunFixture
  include SkillTempHome

  CODE = "K7QF2M"
  REF = "area/example"
  ENV_KEYS = %w[CF_PLANS_ROOT CF_STATE_HOME CLAUDE_CODE_SESSION_ID].freeze

  TEMPLATE = File.expand_path("../../skills/plan/reference/workflow-template.js", __dir__)
  HARNESS = File.expand_path("workflow_harness.mjs", __dir__)
  WORKFLOW = File.read(TEMPLATE).sub("PLAN-SLUG", "example")
                 .gsub("PHASE ONE TITLE", "Build").gsub("PHASE TWO TITLE", "Ship")

  STORY = {
    "hero" => "the admin", "audience" => "platform team", "before" => { "state" => "waits" },
    "turn" => { "moment" => "opens the console" }, "after" => { "outcomes" => [ "ships fast" ] }
  }.freeze

  FILES = {
    "plan.md" => "# Example\n\n## Goal\n\nBuild it.\n",
    "goal.md" => "Build the example.\n",
    "workflow.js" => WORKFLOW,
    "story.json" => JSON.generate(STORY),
    "diagrams/flow.svg" => %(<svg data-diagram-type="flow"></svg>\n),
    "inputs/run.sh" => "echo run\n"
  }.freeze

  # What `approve` reads the code from. The block runs while the prompt is open.
  Terminal = Struct.new(:answer, :meanwhile, :interactive) do
    def tty? = interactive

    def gets
      meanwhile&.call
      "#{answer}\n"
    end
  end

  def setup
    super
    @saved = ENV_KEYS.to_h { |key| [ key, ENV.delete(key) ] }
    @now = Time.now.utc
    @deps = {}
    @dir = File.join(@home, ".claude", "cf", "plans", "area", "example")
    FILES.each { |rel, body| put(rel, body) }
  end

  def teardown
    Dir.glob(File.join(@home, "**", "*"), File::FNM_DOTMATCH).each do |path|
      File.chmod(0o700, path) if File.directory?(path) && !File.symlink?(path)
    end
    @saved.each { |key, value| ENV[key] = value }
    super
  end

  def put(rel, body)
    FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
    File.write(File.join(@dir, rel), body)
  end

  def cli(*argv, answer: CODE, meanwhile: nil, tty: true, env: {}, parents: [])
    out = StringIO.new
    status = PlanRun::CLI.run(argv, out: out, err: StringIO.new, stdin: Terminal.new(answer, meanwhile, tty),
                                    env: env, parents: -> { parents }, clock: -> { @now }, code: -> { CODE }, **@deps)
    [ status, out.string ]
  end

  def check(*flags, env: {})
    status, out = cli("check", REF, *flags, env: env)
    [ status, JSON.parse(out) ]
  end

  def approve(*flags, **options) = cli("approve", REF, *flags, **options)

  PR = "https://github.com/acme/widgets/pull/7"

  def session(id) = { "CLAUDE_CODE_SESSION_ID" => id }

  def scratch = File.join(@home, "scratch").tap { |dir| FileUtils.mkdir_p(dir) }

  def stage(*flags, id: "s1", out: scratch)
    status, text = cli("stage", REF, "--out", out, *flags, env: id ? session(id) : {})
    [ status, JSON.parse(text) ]
  end

  def staged(*flags, **options)
    status, body = stage(*flags, **options)
    assert_equal 0, status, body.inspect
    body
  end

  def run_folder = File.join(@home, ".claude", "cf", "plan-runs", "area", "example")

  def note(run) = JSON.parse(File.read(File.join(run_folder, "runs", "#{run}.json")))

  def approved_plan
    assert_equal 0, approve[0]
  end
end
