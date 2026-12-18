# frozen_string_literal: true

# Learning Loop: the same goal, run three times, should not make the
# same mistake three times. agentic 0.5 assembles each task's agent and
# writes the choice to the journal (an `agent_built` line: which
# composition, chosen_by what, and why). When a journaled run finishes,
# the CompositionLedger folds it into scores per slot; the next run
# reads them. Run 1 has no evidence, takes the default composition on
# model A, and fails. Run 2 sees A's loss and tries candidate model B,
# which works. Run 3 picks B again because B is now promoted.
#
# The providers are the stand-ins: WebMock answers OpenAI's Chat
# Completions API, which agentic uses for non-reasoning OpenAI models
# (net connect disabled, so nothing leaves the machine). Model A
# answers every task with a 400; model B answers. The planner, the
# assembly, the orchestrator, RubyLLM's chat, the journal and the
# ledger are the real code, and the journal, ledger and agent store all
# live in a tmpdir - nothing is written under ~/.agentic.
#
#   bundle exec ruby examples/learning_loop.rb
#
# Runs offline; exits 1 unless run 1 fails on the default, run 2
# switches to B on evidence naming A's loss and succeeds, run 3 keeps
# the promoted B, and the ledger shows B promoted.

require "bundler/setup"
require "agentic"
require "webmock"
require "json"
require "tmpdir"

Agentic.logger.level = :fatal
WebMock.enable!
WebMock.disable_net_connect!

MODEL_A = "gpt-4o-mini"
MODEL_B = "gpt-4.1-mini"
DIR = Dir.mktmpdir("learning_loop")
TASK_CALLS = [] # which model each task request went to

Agentic.configure do |c|
  c.access_token = "offline"
  c.agent_store_path = File.join(DIR, "agents")
  c.candidate_models = [{model: MODEL_B, provider: "openai"}]
end

def reply(model, text)
  {status: 200, headers: {"Content-Type" => "application/json"},
   body: {id: "chatcmpl-#{TASK_CALLS.size}", object: "chat.completion", model: model,
          choices: [{index: 0, message: {role: "assistant", content: text}, finish_reason: "stop"}],
          usage: {prompt_tokens: 200, completion_tokens: 50, total_tokens: 250}}.to_json}
end

PLAN = {tasks: [{id: "triage", description: "Sort this week's bug reports by severity",
                 agent: {name: "Triager", description: "Sorts bug reports", instructions: "Most severe first"},
                 depends_on: [], needs: [], on_failure: "skip_dependents", capabilities: []}]}.to_json
FORMAT = {format: "list", sections: ["Bugs"], length: "short"}.to_json

WebMock.stub_request(:post, "https://api.openai.com/v1/chat/completions").to_return do |request|
  body = JSON.parse(request.body)
  case body.dig("response_format", "json_schema", "name")
  when "tasks" then reply(body["model"], PLAN) # the planner
  when "answer_format" then reply(body["model"], FORMAT)
  else
    TASK_CALLS << body["model"]
    next reply(MODEL_B, "1. checkout 500s\n2. slow search\n3. typo in footer") if body["model"] == MODEL_B
    {status: 400, headers: {"Content-Type" => "application/json"},
     body: {error: {message: "#{body["model"]} can't do this", type: "invalid_request_error"}}.to_json}
  end
end

HOME_DOT = File.join(Dir.home, ".agentic")
home_snapshot = -> { Dir.glob(File.join(HOME_DOT, "**", "*")).to_h { |f| [f, File.mtime(f)] } }
before_home = home_snapshot.call
ledger = Agentic::CompositionLedger.new(path: File.join(DIR, "ledger.json"))
runs = (1..3).map do |n|
  path = File.join(DIR, "run-#{n}.jsonl")
  result = Agentic.run("Triage this week's bug reports", model: MODEL_A, journal: path, ledger: ledger)
  state = Agentic::ExecutionJournal.replay(path: path, mode: :strict)
  {status: result.status, built: state.events.find { |e| e[:event] == "agent_built" }, state: state}
end

puts "LEARNING LOOP (one goal, three runs, one ledger)"
puts
runs.each_with_index do |run, i|
  built = run[:built]
  puts "  run #{i + 1}: #{run[:status]} on #{built[:composition][:model]} (chosen_by: #{built[:chosen_by]})"
  puts "         reason: #{built[:reason] || "-"}"
end
signature = runs.first[:built][:signature]
standing = ledger.lookup(signature)
a_id, b_id = runs[0][:built][:composition_id], runs[1][:built][:composition_id]
puts
puts "  ledger, slot #{signature}:"
standing.entries.each_value do |e|
  puts "    #{e.composition_id}: #{e.successes}/#{e.runs} won#{" - PROMOTED" if standing.promoted_id == e.composition_id}"
end
puts "  task requests went to: #{TASK_CALLS.join(", ")}; journaled cost: #{runs.sum { |r| r[:state].total_cost.to_f }.round(6)} USD"
puts

one, two, three = runs.map { |r| r[:built] }
failures = []
failures << "run 1 should take the default on A" unless one[:chosen_by] == "default" && one[:composition][:model] == MODEL_A
failures << "run 1 should fail" if runs[0][:status] == :completed
failures << "run 2 should choose B on evidence" unless two[:chosen_by] == "evidence" && two[:composition][:model] == MODEL_B
failures << "run 2's reason should name A's loss" unless two[:reason].to_s.include?("#{a_id} lost")
failures << "run 2 should succeed" unless runs[1][:status] == :completed
failures << "run 3 should keep promoted B" unless three[:composition_id] == b_id && three[:reason].to_s.include?("#{b_id} promoted")
failures << "run 3 should succeed" unless runs[2][:status] == :completed
failures << "ledger should show B promoted" unless standing.promoted_id == b_id
failures << "A was asked again after losing" unless [MODEL_A, MODEL_B, MODEL_B] == TASK_CALLS
failures << "something was written under ~/.agentic" unless home_snapshot.call == before_home
failures << "the ledger isn't in the tmpdir" unless File.exist?(File.join(DIR, "ledger.json"))

puts "  the loop, on the record: run 1 had nothing to go on and paid for"
puts "  it; the journal said so; the ledger folded that into a score; run"
puts "  2 read the score, tried the untried candidate, and said why in its"
puts "  own agent_built line; run 3 didn't experiment at all - B had won"
puts "  and was promoted. no prompt got smarter. the evidence did the"
puts "  choosing, and every choice can be read back out of a journal."
puts "  failures: #{failures.empty? ? "none" : failures.join("; ")}"
FileUtils.remove_entry(DIR)
exit(failures.empty? ? 0 : 1)
