namespace :demo do
  desc "Crawl the three fake websites (needs bin/rails server and bin/crawl)"
  task crawl: :environment do
    abort "development only" unless Rails.env.development?

    # Only what belongs to the fake sites, so the demo can run again.
    seed = "http://news.localhost:8108/"
    fake = Url.where(host: Host.where("origin LIKE '%.localhost:8108' OR origin IN ('http://169.254.169.254', 'http://127.0.0.1:5432')"))
    Link.where(from_id: fake).or(Link.where(to_id: fake)).delete_all
    Page.where(url_id: fake).delete_all
    fake.delete_all
    started = Time.current
    Frontier.add([ seed ], depth: 0)
    puts "Seed: #{seed}"

    loop do
      sleep 2
      waiting = fake.where(due_at: ..5.seconds.from_now).count
      puts "  #{fake.group(:status).count}, waiting: #{waiting}"
      break if waiting.zero? || Time.current - started > 60
    end

    puts "", "Skipped: #{fake.where(status: "skipped").pluck(:url, :reason).map { |url, reason| "#{url} (#{reason})" }.join(", ")}"
    puts "Redirected: #{fake.where(status: "redirected").pluck(:url, :reason).map { |pair| pair.join(" -> ") }.join(", ")}"
    puts "To try again later: #{fake.where("attempts > 0").pluck(:url, :reason).map { |url, reason| "#{url} (#{reason})" }.join(", ")}"
    pages = Page.where(url_id: fake)
    puts "#{pages.where(duplicate_of_id: nil).count} pages and #{pages.where.not(duplicate_of_id: nil).count} copies"
    puts "The endless calendar was visited #{fake.where("url LIKE '%/calendar%'").where(status: "fetched").count} times"
    Host.where(origin: %w[news shop mirror].map { |name| "http://#{name}.localhost:8108" }).find_each do |host|
      times = host.urls.where.not(fetched_at: nil).where.not(reason: "robots.txt").or(host.urls.where(status: "fetched")).order(:fetched_at).pluck(:fetched_at)
      puts "#{host.origin}: #{times.size} requests, at least #{times.each_cons(2).map { |a, b| b - a }.min&.round(3)}s apart (asked for #{host.delay}s)"
    end
  end
end
