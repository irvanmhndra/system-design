// The part of a search box that is easy to get wrong, without any page around it.
//
// - It waits until the typing pauses (DEBOUNCE ms): "coffee" typed fast is one
//   request, not six.
// - Answers can overtake each other: the one for "c" may arrive after the one for
//   "co". Each request has a number, and only the newest may be shown; the older
//   ones are aborted too, but an abort can come too late.
// - What was asked before is remembered, so going back is instant.
// - A failure shows nothing. Suggestions are a help; searching works without them.
class Typeahead {
  constructor({ fetchSuggestions, fetchHistory, show, debounce = 80, remember = 200 }) {
    Object.assign(this, { fetchSuggestions, fetchHistory, show, debounce, remember });
    this.newest = 0;
    this.known = new Map();
  }

  type(text) {
    clearTimeout(this.timer);
    this.abort?.abort();
    const number = ++this.newest;
    const known = this.known.get(text);
    if (known && known.until > Date.now()) return this.show(text, known.items);
    this.timer = setTimeout(() => this.ask(text, number), this.debounce);
  }

  // Closes the list for good: an answer on its way must not open it again.
  cancel() {
    clearTimeout(this.timer);
    this.abort?.abort();
    this.newest++;
  }

  forget() { this.cancel(); this.known.clear(); }

  async ask(text, number) {
    const abort = (this.abort = new AbortController());
    const nothing = () => null;
    const [mine, all] = await Promise.all([this.fetchHistory(text, abort.signal).catch(nothing), this.fetchSuggestions(text, abort.signal).catch(nothing)]);
    if (number !== this.newest) return;
    const items = Typeahead.merge(mine ?? [], all?.suggestions ?? []);
    if (mine && all?.complete) {
      this.known.set(text, { items, until: Date.now() + 30_000 });
      if (this.known.size > this.remember) this.known.delete(this.known.keys().next().value);
    }
    this.show(text, items);
  }

  // One's own searches first, a few of them; nothing twice.
  static merge(mine, all, limit = 8) {
    const own = mine.slice(0, 3);
    return [...own.map((text) => ({ text, mine: true })), ...all.filter((text) => !own.includes(text)).map((text) => ({ text, mine: false }))].slice(0, limit);
  }
}
if (typeof module !== "undefined") module.exports = Typeahead;
