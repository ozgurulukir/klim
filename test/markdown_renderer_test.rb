# frozen_string_literal: true

require_relative "test_helper"

class MarkdownRendererTest < AuditManagerTestCase
  def test_markdown_renderer_renders_gfm_and_neutralizes_xss
    md = <<~MD
      # Baslik

      | Sutun A | Sutun B |
      |---|---|
      | 1 | 2 |

      <script>alert("xss")</script>
      [kotu](javascript:alert(1))
    MD

    html = AuditManager::MarkdownRenderer.render(md)
    assert_includes html, "<h1"
    assert_includes html, "<table>"
    refute_includes html, "<script>"
    refute_includes html, "javascript:alert"
  end

  def test_markdown_renderer_sanitizes_footnotes_and_abbreviation_ials
    footnote_html = AuditManager::MarkdownRenderer.render(
      "x[^1] y[^2]\n\n[^1]: <script>alert(1)</script>\n\n[^2]: [bad](javascript:alert(1)) [data](data:text/html,x) [vb](vbscript:msgbox(1))\n"
    )
    refute_includes footnote_html, "<script>"
    refute_includes footnote_html, "</script>"
    %w[javascript: data: vbscript:].each { |scheme| refute_includes footnote_html, scheme }

    abbrev_html = AuditManager::MarkdownRenderer.render("ABBR\n\n*[ABBR]: x\n{: onclick=\"alert(1)\"\n}\n")
    refute_includes abbrev_html, "onclick"
    refute_includes abbrev_html, "alert(1)"
    assert_includes abbrev_html, "<abbr"
  end

  def test_markdown_renderer_neutralizes_raw_html_ial_and_obfuscated_urls
    r = AuditManager::MarkdownRenderer
    raw = r.render("{::nomarkdown}<script>alert(1)</script>{:/nomarkdown}")
    assert_includes raw, "&lt;script&gt;"
    refute_includes raw, "<script>"

    comment = r.render("<!--><script>alert(1)</script>-->")
    refute_includes comment, "<script>"

    meta = r.render("<meta http-equiv=\"refresh\" content=\"0;url=//evil\">")
    refute_includes meta, "http-equiv"
    refute_includes meta, "<meta"

    ial = r.render("[x](foo){: onclick=\"alert(1)\"}")
    assert_includes ial, "<a href=\"foo\">x</a>"
    refute_includes ial, "onclick"

    ["javascript:", "&#106;avascript:", "java\tscript:", "java\nscript:", "vbscript:", "data:"].each do |scheme|
      out = r.render("[x](#{scheme}alert(1))")
      assert_includes out, "href=\"#\"", "scheme #{scheme.inspect} bypassed: #{out}"
    end
    assert_includes r.render("![i](data:text/html,x)"), "src=\"#\""

    # Named HTML5 entities can hide the scheme separator or whitespace.
    ["javascript&colon;alert(1)", "&#106;avascript&colon;alert(1)"].each do |url|
      out = r.render("[x](#{url})")
      assert_includes out, "href=\"#\"", "named-entity url #{url.inspect} bypassed: #{out}"
    end
    img = r.render("![i](data&colon;image/svg+xml,x)")
    assert_includes img, "src=\"#\""
    refute_includes img, "data&colon;"
    assert_includes r.render("[ok](https://example.test/safe)"), "href=\"https://example.test/safe\""

    # Inner text survives unwrapping and legitimate URLs still render.
    assert_includes r.render("<b>bold</b> and <i>italic</i>"), "bold and italic"
    assert_includes r.render("[ok](https://example.test/a?b=1)"), "href=\"https://example.test/a?b=1\""
    assert_includes r.render("[mail](mailto:a@b.test)"), "href=\"mailto:a@b.test\""
    assert_includes r.render("- [x] done"), "checked=\"checked\""
  end

  def test_markdown_renderer_escapes_unsafe_abbreviation_values
    r = AuditManager::MarkdownRenderer
    out = r.render("*[<img src=x onerror=alert(1)>]: t\n\n[<img src=x onerror=alert(1)>]\n")
    assert_includes out, "&lt;img src=x onerror=alert(1)&gt;"
    refute_includes out, "<img"
    refute_includes out, "<abbr"

    svg_abbr = r.render("*[<svg/onload=alert(1)>]: t\n\n[<svg/onload=alert(1)>]\n")
    assert_includes svg_abbr, "&lt;svg/onload=alert(1)&gt;"
    refute_includes svg_abbr, "<svg"

    # Safe abbreviations and escaped titles keep their semantic markup.
    safe = r.render("ABBR\n\n*[ABBR]: <script>alert(1)</script>\n{: onclick=\"alert(1)\"\n}\n")
    assert_includes safe, "<abbr title=\"&lt;script&gt;alert(1)&lt;/script&gt;\">ABBR</abbr>"
    refute_includes safe, "onclick"
  end

  def test_markdown_renderer_escapes_math_with_ial_attributes
    r = AuditManager::MarkdownRenderer
    inline = r.render("a $$<script>alert(1)</script>$${: .x} b")
    assert_includes inline, "\\(&lt;script&gt;alert(1)&lt;/script&gt;\\)"
    refute_includes inline, "<script>"
    refute_includes inline, "<span"

    block = r.render("$$<script>alert(1)</script>$${: .x}\n")
    assert_includes block, "\\[&lt;script&gt;alert(1)&lt;/script&gt;\\]"
    refute_includes block, "<script>"
    refute_includes block, "<div"
  end

  def test_markdown_renderer_forbids_inline_options
    r = AuditManager::MarkdownRenderer
    bogus_engine = r.render("{::options math_engine=\"bogus\" /}\n\n$$<script>alert(1)</script>$$\n")
    assert_includes bogus_engine, "\\[&lt;script&gt;alert(1)&lt;/script&gt;\\]"
    refute_includes bogus_engine, "<script>"

    prefix = r.render("{::options footnote_prefix=\"<img src=x onerror=alert(1)>\" /}\n\nx[^1]\n\n[^1]: y\n")
    assert_includes prefix, "id=\"fnref:1\""
    refute_includes prefix, "<img"
    refute_includes prefix, "onerror"

    link_text = r.render("{::options footnote_link_text=\"<script>alert(1)</script>\" /}\n\nx[^1]\n\n[^1]: y\n")
    refute_includes link_text, "<script>"
    assert_includes link_text, ">1</a>"

    auto_id = r.render("{::options auto_id_prefix=\"<img src=x onerror=alert(1)>\" /}\n\n# Heading\n")
    assert_includes auto_id, "id=\"heading\""
    refute_includes auto_id, "<img"
  end

  def test_markdown_renderer_checks_blockquote_cite_url
    r = AuditManager::MarkdownRenderer
    ["javascript:alert(1)", "javascript&colon;alert(1)", "data:text/html,x"].each do |url|
      out = r.render("> q\n{: cite=\"#{url}\"}\n")
      assert_includes out, "<blockquote cite=\"#\">", "cite #{url.inspect} bypassed: #{out}"
      refute_includes out, url
    end
    assert_includes r.render("> q\n{: cite=\"https://example.test\"}\n"),
                    "<blockquote cite=\"https://example.test\">"
  end

  def test_markdown_renderer_preserves_safe_ial_refs_while_stripping_attrs
    r = AuditManager::MarkdownRenderer
    toc = r.render("* TOC\n{:toc onclick=\"alert(1)\" cite=\"javascript:alert(1)\"}\n\n# Heading\n\n## Sub\n")
    assert_includes toc, "id=\"markdown-toc\""
    assert_includes toc, "href=\"#heading\""
    assert_includes toc, "href=\"#sub\""
    refute_includes toc, "onclick"
    refute_includes toc, "javascript:"

    footnotes = r.render("x[^1]\n\n* Footnotes\n{:footnotes}\n\n[^1]: y\n")
    assert_includes footnotes, "<div class=\"footnotes\""
    refute_includes footnotes, "Footnotes"
  end

  def test_markdown_renderer_handles_deep_nesting_gracefully
    r = AuditManager::MarkdownRenderer
    deep = r.render(("- " * 300) + "x")
    assert_includes deep, "<pre>"
    assert_includes deep, "x</pre>"

    deep_html = r.render(("- " * 300) + "<script>alert(1)</script>")
    assert_includes deep_html, "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute_includes deep_html, "<script>"
  end
end
