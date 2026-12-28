# frozen_string_literal: true

use_helper Nanoc::Helpers::Rendering
use_helper Nanoc::Helpers::HTMLEscape

module KlimSiteHelpers
  UI_STRINGS = {
    "en" => {
      skip_to_content: "Skip to content",
      nav_docs: "Docs",
      nav_use_cases: "Use Cases",
      nav_architecture: "Architecture",
      nav_reference: "Reference",
      nav_github: "GitHub",
      nav_rubygems: "RubyGems",
      menu_open: "Toggle navigation",
      theme_toggle: "Toggle color theme",
      lang_label: "Language",
      docs_sidebar_title: "Documentation",
      on_this_page: "Documentation",
      edit_on_github: "Edit source on GitHub",
      prev_page: "Previous",
      next_page: "Next",
      copy: "Copy",
      copied: "Copied",
      footer_tagline: "User-level, cross-platform Ruby CLI and local dashboard for headless coding agents.",
      footer_docs: "Documentation",
      footer_links: "Links",
      footer_license: "Released under the MIT License.",
      footer_built_with: "Built with pure Ruby & Nanoc (zero Node.js)."
    },
    "tr" => {
      skip_to_content: "İçeriğe geç",
      nav_docs: "Dokümanlar",
      nav_use_cases: "Senaryolar",
      nav_architecture: "Mimari",
      nav_reference: "Referans",
      nav_github: "GitHub",
      nav_rubygems: "RubyGems",
      menu_open: "Menüyü aç/kapat",
      theme_toggle: "Renk temasını değiştir",
      lang_label: "Dil",
      docs_sidebar_title: "Dokümantasyon",
      on_this_page: "Dokümantasyon",
      edit_on_github: "Kaynağı GitHub'da düzenle",
      prev_page: "Önceki",
      next_page: "Sonraki",
      copy: "Kopyala",
      copied: "Kopyalandı",
      footer_tagline: "Headless coding agent'lar için kullanıcı seviyesi, çapraz platform Ruby CLI ve yerel dashboard.",
      footer_docs: "Dokümantasyon",
      footer_links: "Bağlantılar",
      footer_license: "MIT Lisansı ile yayınlanmıştır.",
      footer_built_with: "Saf Ruby ve Nanoc ile derlenmiştir (sıfır Node.js)."
    }
  }.freeze

  def base_path
    bp = (@config[:base_path] || "").to_s.strip
    bp = "" if bp == "/"
    bp.sub(%r{/+\z}, "")
  end

  def site_url(path = "/")
    return path if path.nil? || path.empty?
    return path if path.start_with?("http://", "https://", "mailto:", "#", "//")

    normalized = path.start_with?("/") ? path : "/#{path}"
    bp = base_path
    return normalized if bp.empty?
    return normalized if normalized == bp || normalized.start_with?("#{bp}/")

    "#{bp}#{normalized}"
  end

  def asset_url(path)
    site_url("/assets/#{path.sub(%r{\A/+}, '')}")
  end

  def current_lang
    explicit = @item[:lang]
    return explicit.to_s if explicit && !explicit.to_s.empty?

    @item.identifier.to_s.start_with?("/tr/") ? "tr" : "en"
  end

  def t(key)
    lang = current_lang
    dict = UI_STRINGS.fetch(lang, UI_STRINGS["en"])
    dict.fetch(key.to_sym) { UI_STRINGS["en"].fetch(key.to_sym, key.to_s) }
  end

  def home_path(lang = current_lang)
    lang == "tr" ? "/tr/" : "/"
  end

  def clean_route(item)
    id = item.identifier.to_s
    return "/" if id == "/index.html"
    return id.sub(/index\.html\z/, "") if id.end_with?("/index.html")

    "#{item.identifier.without_ext}/"
  end

  def alt_lang_url(target_lang)
    id = @item.identifier.to_s
    return site_url(home_path(target_lang)) if id == "/404.html"

    raw_path = clean_route(@item)
    if target_lang == "tr"
      candidate = raw_path.start_with?("/tr/") ? raw_path : "/tr#{raw_path}"
    else
      candidate = raw_path.start_with?("/tr/") ? raw_path.sub(%r{\A/tr}, "") : raw_path
      candidate = "/" if candidate.empty?
    end

    exists = @items.any? { |it| it.identifier.to_s.end_with?(".md", ".html") && clean_route(it) == candidate }
    site_url(exists ? candidate : home_path(target_lang))
  end

  def is_active?(item)
    item.identifier.to_s == @item.identifier.to_s
  end

  def doc_items_for(lang = current_lang)
    @items.select do |it|
      it[:kind] == "doc" && (it[:lang] || "en").to_s == lang.to_s
    end.sort_by do |it|
      [it[:order].to_i.zero? ? 999 : it[:order].to_i, it[:title].to_s.downcase]
    end
  end

  def grouped_docs_for(lang = current_lang)
    groups = {}
    doc_items_for(lang).each do |it|
      cat = (it[:category] || (lang == "tr" ? "Dokümantasyon" : "Documentation")).to_s
      groups[cat] ||= []
      groups[cat] << it
    end
    groups
  end

  def prev_next_docs(item = @item)
    docs = doc_items_for((item[:lang] || current_lang).to_s)
    idx = docs.index { |it| it.identifier.to_s == item.identifier.to_s }
    return [nil, nil] unless idx

    prev_item = idx.positive? ? docs[idx - 1] : nil
    next_item = idx < docs.length - 1 ? docs[idx + 1] : nil
    [prev_item, next_item]
  end

  def github_source_url(item = @item)
    rel = item[:source_doc]
    return "#{@config[:repo_url]}/tree/#{@config[:default_branch]}" unless rel

    "#{@config[:repo_url]}/blob/#{@config[:default_branch]}/#{rel}"
  end
end

include KlimSiteHelpers

class BasePathLinksFilter < Nanoc::Filter
  identifier :base_path_links

  def run(content, _params = {})
    bp = (@config[:base_path] || "").to_s.strip
    bp = "" if bp == "/"
    bp = bp.sub(%r{/+\z}, "")
    return content if bp.empty?

    bare = bp.sub(%r{\A/+}, "")
    escaped = Regexp.escape(bare)
    content.gsub(/\b(href|src)="(\/(?!\/|#{escaped}(?:\/|"|$))[^"]*)"/) do
      attr = Regexp.last_match(1)
      path = Regexp.last_match(2)
      %(#{attr}="#{bp}#{path}")
    end
  end
end

class CalloutBlocksFilter < Nanoc::Filter
  identifier :callout_blocks

  LABELS = {
    "en" => {
      "NOTE" => { cls: "callout-note", label: "Note" },
      "TIP" => { cls: "callout-tip", label: "Tip" },
      "IMPORTANT" => { cls: "callout-important", label: "Important" },
      "WARNING" => { cls: "callout-warning", label: "Warning" },
      "CAUTION" => { cls: "callout-caution", label: "Caution" }
    },
    "tr" => {
      "NOTE" => { cls: "callout-note", label: "Not" },
      "TIP" => { cls: "callout-tip", label: "İpucu" },
      "IMPORTANT" => { cls: "callout-important", label: "Önemli" },
      "WARNING" => { cls: "callout-warning", label: "Uyarı" },
      "CAUTION" => { cls: "callout-caution", label: "Dikkat" }
    }
  }.freeze

  def run(content, _params = {})
    lang = (@item[:lang] || (@item.identifier.to_s.start_with?("/tr/") ? "tr" : "en")).to_s
    dict = LABELS.fetch(lang, LABELS["en"])
    content.gsub(%r{<blockquote>\s*<p>\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*(.*?)</p>(.*?)</blockquote>}m) do
      kind = Regexp.last_match(1)
      first = Regexp.last_match(2).strip
      rest = Regexp.last_match(3)
      meta = dict.fetch(kind)
      body = first.empty? ? rest : "<p>#{first}</p>#{rest}"
      %(<div class="callout #{meta[:cls]}" role="note"><div class="callout-title">#{meta[:label]}</div>#{body}</div>)
    end
  end
end
