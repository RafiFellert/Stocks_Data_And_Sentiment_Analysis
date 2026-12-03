library(dplyr)
library(tidyr)
library(sentimentr)
library(lexicon)

# Parameter: stock ticker prefix used to match input CSVs and name the output CSV.
ticker <- "NVDA"

# Daily stock sentiment from Reddit posts and X posts.
# Output is one row per New York session date.
# daily_baseline_score is the social sentiment to join to prices.
# It has no fixed cap; ordinary days usually fall around -0.5 to 0.5.

# 1. Load Reddit and X CSVs for the target ticker, skipping any prior summary CSV.
setwd("C:/Temp")
csv_files <- list.files(pattern = "\\.csv$", full.names = TRUE)

x_pattern      <- paste0("^", ticker, "_Twitter")
reddit_pattern <- paste0("^", ticker, "_Reddit")

x_files      <- csv_files[grepl(x_pattern, basename(csv_files), ignore.case = TRUE)]
reddit_files <- csv_files[grepl(reddit_pattern, basename(csv_files), ignore.case = TRUE)]
stopifnot(length(reddit_files) >= 1, length(x_files) >= 1)

# Drop URLs so links are not scored as text.
clean_text <- function(x) {
  x <- replace_na(x, "")
  x <- gsub("https?://\\S+", " ", x, perl = TRUE)
  trimws(gsub("\\s+", " ", x))
}

# Reddit: title plus body, weighted later by num_upvotes.
reddit_data <- read.csv(reddit_files[1], stringsAsFactors = FALSE, fileEncoding = "UTF-8") %>%
  transmute(
    source      = "reddit",
    date_posted = date_posted,
    title       = clean_text(title),
    description = clean_text(description),
    num_upvotes = replace_na(suppressWarnings(as.numeric(num_upvotes)), 0)
  )

# X: description only, weighted later by likes.
# Reposts are dropped so the same text is not scored twice.
x_raw <- read.csv(x_files[1], stringsAsFactors = FALSE, fileEncoding = "UTF-8")
if ("is_repost" %in% names(x_raw)) {
  x_raw <- x_raw[!toupper(as.character(x_raw$is_repost)) %in% "TRUE", , drop = FALSE]
}

x_data <- x_raw %>%
  transmute(
    source      = "x",
    date_posted = date_posted,
    title       = "",
    description = clean_text(description),
    num_upvotes = replace_na(suppressWarnings(as.numeric(likes)), 0)
  )

# Timestamps in the files are UTC. post_date is the US session date,
# because a post just after midnight UTC still belongs to the previous New York day.
posts <- bind_rows(reddit_data, x_data) %>%
  mutate(
    date_posted_parsed = as.POSIXct(date_posted, format = "%Y-%m-%dT%H:%M:%OSZ", tz = "UTC"),
    post_date          = as.Date(date_posted_parsed, tz = "America/New_York"),
    Full_Text          = trimws(paste(title, description, sep = " "))
  ) %>%
  filter(!is.na(post_date)) %>%
  arrange(date_posted_parsed) %>%
  mutate(element_id = row_number())

# 2. Social sentiment from sentimentr's general lexicon and its negators/amplifiers.
# ave_sentiment is the post score. sentiment_by() numbers rows 1..n, so
# map_element_id puts the original element_id back on each score.
sentences_obj <- sentimentr::get_sentences(posts$Full_Text)

id_lookup <- data.frame(
  row_idx    = seq_len(nrow(posts)),
  element_id = posts$element_id
)

map_element_id <- function(df, lookup) {
  df %>%
    rename(raw_element_id = element_id) %>%
    left_join(lookup, by = c("raw_element_id" = "row_idx")) %>%
    select(-raw_element_id)
}

baseline_sentiment <- sentiment_by(sentences_obj) %>%
  map_element_id(id_lookup)

# Financial tone, separate from the social score:
# (positive Loughran-McDonald words - negative words) / word count.
lm_hash <- lexicon::hash_sentiment_loughran_mcdonald
lm_pos <- lm_hash$x[lm_hash$y > 0]
lm_neg <- lm_hash$x[lm_hash$y < 0]

loughran_mcdonald_score <- function(texts) {
  tokens <- strsplit(tolower(texts), "[^a-z']+", perl = TRUE)
  vapply(tokens, function(w) {
    w <- w[nzchar(w)]
    n <- length(w)
    if (n == 0) return(0)
    (sum(w %in% lm_pos) - sum(w %in% lm_neg)) / n
  }, numeric(1))
}

# 3. Inside one source, posts share the day's weight in proportion to
# upvotes (Reddit) or likes (X). Likes and upvotes are never pooled,
# because one viral X post would otherwise erase that day's Reddit posts.
posts <- posts %>%
  mutate(
    baseline_raw  = replace_na(baseline_sentiment$ave_sentiment[match(element_id, baseline_sentiment$element_id)], 0),
    financial_raw = loughran_mcdonald_score(Full_Text)
  ) %>%
  group_by(post_date, source) %>%
  mutate(
    source_total_upvotes = sum(num_upvotes, na.rm = TRUE),
    upvote_weight = if_else(
      source_total_upvotes > 0,
      num_upvotes / source_total_upvotes,
      1 / n()
    )
  ) %>%
  ungroup()

# 4. One mean per source per date, then the two source means are averaged
# with equal weight. A date that has only Reddit or only X keeps that source's mean.
daily_by_source <- posts %>%
  group_by(post_date, source) %>%
  summarise(
    post_count      = n(),
    total_upvotes   = sum(num_upvotes, na.rm = TRUE),
    baseline_score  = sum(baseline_raw * upvote_weight, na.rm = TRUE),
    financial_score = sum(financial_raw * upvote_weight, na.rm = TRUE),
    .groups = "drop"
  )

daily_sentiment_summary <- daily_by_source %>%
  group_by(post_date) %>%
  summarise(
    total_upvotes         = sum(total_upvotes),
    daily_baseline_score  = mean(baseline_score),   # social sentiment for the day
    daily_financial_score = mean(financial_score),  # filing-word tone for the day
    .groups = "drop"
  )

output_file <- paste0(ticker, "_daily_sentiment_summary.csv")

write.csv(
  daily_sentiment_summary,
  file = output_file,
  row.names = FALSE,
  fileEncoding = "UTF-8"
)
