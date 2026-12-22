require "rails_helper"
require "open3"

# The browser runs its own copy of the algorithm. One difference in one corner
# case, and two people look at different texts without knowing it.
RSpec.describe "public/ot.js" do
  def node(source, input) = Open3.capture2e("node", "--input-type=module", "-e", source, stdin_data: input.to_json, chdir: Rails.root.join("public").to_s)

  it "gives exactly the same results as app/services/ot.rb" do
    random = Random.new(2)
    cases = Array.new(1000) do
      text = Array.new(random.rand(0..12)) { %w[a b 🥚 é].sample(random:) }.join
      first, second = random_ops(text, random), random_ops(text, random)
      after = random_ops(Ot.apply(text, first), random)
      { text:, first:, second:, after:, applied: Ot.apply(text, first), both: Ot.transform(first, second),
        composed: Ot.apply(Ot.apply(text, first), after), diff: Ot.diff(text, Ot.apply(text, second)) }
    end
    output, status = node(<<~JS, cases)
      import { readFileSync } from "node:fs";
      import assert from "node:assert/strict";
      import { apply, compose, diff, transform } from "./ot.js";
      for (const c of JSON.parse(readFileSync(0, "utf8"))) {
        assert.equal(apply(c.text, c.first), c.applied);
        assert.deepEqual(transform(c.first, c.second), c.both);
        assert.equal(apply(c.text, compose(c.first, c.after)), c.composed);
        assert.deepEqual(diff(c.text, apply(c.text, c.second)), c.diff);
      }
      console.log("ok");
    JS
    expect(output).to eq("ok\n")
    expect(status).to be_success
  end

  it "moves the cursor along with other people's changes" do
    output, = node(<<~JS, nil)
      import { movePosition } from "./ot.js";
      console.log(JSON.stringify([
        movePosition(5, [2, "abc", 8]), movePosition(5, [7, "abc", 3]), movePosition(5, [-3, 7]),
        movePosition(5, [3, -4, 3]), movePosition(5, [5, "abc", 5]),
      ]));
    JS
    expect(output).to eq("[8,5,2,3,5]\n")
  end
end
