class PagesController < ApplicationController
  # How well the words match, times how many OTHER sites link there. Links from
  # the site itself don't count: everyone can link to themselves.
  SEARCH = <<~SQL.squish
    SELECT pages.url_id AS id, urls.url, pages.title, ts_headline('simple', left(pages.text, 5000), query, 'MaxWords=20, MinWords=10') AS snippet,
      ts_rank(searchable, query) * ln(2 + (
        SELECT count(DISTINCT f.host_id) FROM links JOIN urls f ON f.id = links.from_id WHERE links.to_id = urls.id AND f.host_id <> urls.host_id
      )) AS score
    FROM pages JOIN urls ON urls.id = pages.url_id, websearch_to_tsquery('simple', :q) query
    WHERE searchable @@ query AND duplicate_of_id IS NULL
    ORDER BY score DESC, pages.url_id LIMIT 20
  SQL

  def search
    results = Page.connection.select_all(Page.sanitize_sql_array([ SEARCH, { q: params[:q].to_s.delete("\u0000") } ])).to_a
    render json: { results: }
  end

  def show
    page = Page.includes(url: :host).find(params[:id])
    render json: { id: page.url_id, url: page.url.url, title: page.title, text: page.text, duplicate_of: page.duplicate_of_id,
                   fetched_at: page.url.fetched_at, next_visit_at: page.url.due_at, links_out: Link.where(from_id: page.url_id).count, links_in: Link.where(to_id: page.url_id).count }
  end
end
