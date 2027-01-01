# frozen_string_literal: true

# Learning Loop: evidence should change which model does the job, and
# a person should be the one who says so. agentic assembles each task's
# agent and writes the choice to the journal (an `agent_built` line:
# which composition, chosen_by what, and why). Run 1 takes the default,
# model A, and finishes, but nobody judged the answer, so the ledger
# learns nothing from it. A trial then puts A and B through the same
# forty triage questions with a judge that scores every reply, and its
# verdict recommends B. Run 2 still uses A: a verdict only recommends.
# Then a person approves it, and run 3 uses B.
#
# The providers are the stand-ins: WebMock answers OpenAI's Responses
# API (net connect disabled, so nothing leaves the machine). Model A
# gets one trial question in four right; model B misses one in twenty.
# The planner, the assembly, the orchestrator, RubyLLM's chat, the trial
# runner, its judge, the journal and the ledger are the real code, and
# everything they write goes in a tmpdir, nothing under ~/.agentic.
#
#   bundle exec ruby examples/learning_loop.rb
#
# Runs offline; exits 1 unless an unjudged run moves no score, approving
# B before the trial is refused, the verdict alone changes nothing, and
# B runs only after a person approves it.

require "bundler/setup"
require "agentic"
require "webmock"
require "json"
require "tmpdir"
require "stringio"

Agentic.logger.level = :fatal
WebMock.enable!
WebMock.disable_net_connect!

MODEL_A = "gpt-5.4-mini"
MODEL_B = "gpt-6-luna"
DIR = Dir.mktmpdir("learning_loop")
TASK_CALLS = [] # which model each live task request went to
SLOT = "triager:text_generation"

Agentic.configure do |c|
  c.access_token = "offline"
  c.agent_store_path = File.join(DIR, "agents")
  c.candidate_models = [{model: MODEL_B, provider: "openai"}]
end

def reply(model, text)
  {status: 200, headers: {"Content-Type" => "application/json"},
   body: {id: "resp_1", object: "response", model: model, status: "completed",
          output: [{type: "message", id: "m", role: "assistant", content: [{type: "output_text", text: text}]}],
          usage: {input_tokens: 200, output_tokens: 50, total_tokens: 250}}.to_json}
end

PLAN = {tasks: [{id: "triage", description: "Sort this week's bug reports by severity",
                 agent: {name: "Triager", description: "Sorts bug reports", instructions: "Most severe first"},
                 depends_on: [], needs: [], on_failure: "skip_dependents", capabilities: []}]}.to_json
FORMAT = {format: "list", sections: ["Bugs"], length: "short"}.to_json

WebMock.stub_request(:post, "https://api.openai.com/v1/responses").to_return do |request|
  body = JSON.parse(request.body)
  case body.dig("text", "format", "name")
  when "tasks" then reply(body["model"], PLAN) # the planner
  when "answer_format" then reply(body["model"], FORMAT)
  else
    # A trial sends its question as written; a live task wraps it in agentic's prompt
    if (question = request.body[/Report pair (\d+):/, 1]&.to_i)
      right = (body["model"] == MODEL_B) ? question % 20 != 0 : question % 4 == 0
      next reply(body["model"], right ? "checkout" : "footer")
    end
    TASK_CALLS << body["model"]
    reply(body["model"], "1. checkout 500s\n2. slow search\n3. typo in footer")
  end
end

# The trial: same role, purpose and instructions as the live task, so
# what it proves is the composition the live task would run.
SUITE = Agentic::Trials::Suite.new({
  "name" => "triage", "version" => "1", "estimated_cost_per_run" => 0.001,
  "judge" => {"version" => "1", "error_rate" => 0.0},
  "tasks" => (1..40).map { |i|
    {"id" => "pair-#{i}", "input" => "Report pair #{i}: checkout returns 500s, or a typo in the footer. Which is worse?",
     "assertions" => [{"type" => "contains", "value" => "checkout"}]}
  }
})
MATRIX = Agentic::Trials::Matrix.new({
  "name" => "model", "design" => {"type" => "verdict"},
  "base" => {"role" => "Triager", "purpose" => "Sorts bug reports", "instructions" => "Most severe first",
             "model" => MODEL_A,
             "capabilities" => [{"name" => "text_generation", "version" => "1.0.0"}]},
  "factors" => [{"name" => "model", "levels" => [{"name" => "a"},
    {"name" => "b", "model" => {"name" => MODEL_B, "provider" => "openai"}}]}],
  "effect_of_interest" => 0.3, "decision" => {"min_gain" => 0.2, "alpha" => 0.05}, "validity" => {"days" => 90}
})

HOME_DOT = File.join(Dir.home, ".agentic")
home_snapshot = -> { Dir.glob(File.join(HOME_DOT, "**", "*")).to_h { |f| [f, File.mtime(f)] } }
before_home = home_snapshot.call
ledger = Agentic::CompositionLedger.new(path: File.join(DIR, "ledger.json"))
live_run = lambda do |n|
  path = File.join(DIR, "run-#{n}.jsonl")
  result = Agentic.run("Triage this week's bug reports", model: MODEL_A, journal: path, ledger: ledger)
  state = Agentic::ExecutionJournal.replay(path: path, mode: :strict)
  {status: result.status, built: state.events.find { |e| e[:event] == "agent_built" }}
end

# Run 1: the default, and no judge
run1 = live_run.call(1)
unjudged = ledger.lookup(SLOT).entries.fetch(run1[:built][:composition_id])

# The trial, by a judge this configuration lists. --fold puts it in the ledger.
Agentic.configure { |c| c.judges = [Agentic::Trials::Judge.new(SUITE).entry] }
trial = Agentic::Trials::Runner.new(suite: SUITE, matrix: MATRIX, repetitions: 1, budget: 1.0, seed: 7,
  fold: true, ledger: ledger, out: File.join(DIR, "trial"), io: StringIO.new)
b_id = Agentic::Trials::Assembly.new(MATRIX, Agentic::Trials::Design.conditions(MATRIX).last).composition.id
refused = begin
  ledger.approve(SLOT, b_id, by: "Ada")
  nil
rescue ArgumentError => e
  e.message
end
verdict = trial.run.verdict

# Run 2: B is recommended, and nobody has approved it
run2 = live_run.call(2)

# Run 3: a person says yes (from a shell: agentic ledger approve SLOT ID --by Ada)
ledger.approve(SLOT, b_id, by: "Ada", verdict_id: verdict.id)
run3 = live_run.call(3)

standing = ledger.lookup(SLOT)
plain = ->(text) { text.to_s.gsub(/v-\h{8}-[\h-]+/, "v-...") } # verdict ids are random
puts "LEARNING LOOP (the trial recommends, a person decides)"
puts
show = lambda do |n, run|
  puts "  run #{n}: #{run[:status]} on #{run[:built][:composition][:model]} (chosen_by: #{run[:built][:chosen_by]})"
  puts "         reason: #{plain.call(run[:built][:reason])}"
end
show.call(1, run1)
puts "         the ledger: #{unjudged.unjudged} unjudged, #{unjudged.successes} wins, #{unjudged.failures} losses"
puts
puts "  approve B now? refused: #{refused}"
puts
puts "  the trial: #{SUITE.tasks.size} questions, both models, every reply judged"
standing.entries.each_value { |e| puts "    #{e.composition.model}: #{e.successes}/#{e.runs} right" }
puts "    verdict: #{verdict.outcome} #{b_id}#{" (invalid)" unless verdict.valid}"
puts
show.call(2, run2)
puts
puts "  Ada approves #{b_id}"
puts
show.call(3, run3)
puts

failures = []
failures << "a live run failed" unless [run1, run2, run3].all? { |r| r[:status] == :completed }
failures << "run 1 should take the default on A" unless run1[:built][:chosen_by] == "default" && run1[:built][:composition][:model] == MODEL_A
failures << "an unjudged run moved a score" unless unjudged.unjudged == 1 && unjudged.successes.zero? && unjudged.failures.zero?
failures << "B was approved with no verdict" unless refused.to_s.include?("no valid, unexpired promote verdict")
failures << "the trial should recommend B" unless verdict.valid && verdict.outcome == "promote" && verdict.candidate == b_id
failures << "run 2 should stay on A" unless run2[:built][:chosen_by] == "default" && run2[:built][:composition][:model] == MODEL_A
failures << "run 2's reason should name the recommendation" unless run2[:built][:reason].to_s.include?(verdict.id)
failures << "run 3 should use the approved B" unless run3[:built][:chosen_by] == "evidence" && run3[:built][:composition_id] == b_id
failures << "live requests went to the wrong models" unless [MODEL_A, MODEL_A, MODEL_B] == TASK_CALLS
failures << "something was written under ~/.agentic" unless home_snapshot.call == before_home
failures << "the ledger isn't in the tmpdir" unless File.exist?(File.join(DIR, "ledger.json"))

puts "  the loop, on the record: run 1 finished, and finishing proved"
puts "  nothing, so no score moved. the trial asked both models the same"
puts "  questions and judged every answer. run 2 knew B had won, said so"
puts "  in its own agent_built line, and stayed on A, because a verdict is"
puts "  advice. run 3 changed models because Ada said yes, and the"
puts "  approval names the verdict she said yes to."
puts "  failures: #{failures.empty? ? "none" : failures.join("; ")}"
FileUtils.remove_entry(DIR)
exit(failures.empty? ? 0 : 1)
