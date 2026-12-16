#ifndef CCURL_H
#define CCURL_H

#include <curl/curl.h>
#include <stdbool.h>

typedef enum {
  CCURL_LIST,
  CCURL_LIST_DETAILS,
  CCURL_DOWNLOAD,
  CCURL_UPLOAD
} CCurlOperation;

typedef struct {
  curl_off_t size;
  curl_off_t modification_time;
} CCurlFileInfo;

typedef struct {
  struct curl_slist *commands;
  CCurlFileInfo *file_info;
  curl_off_t offset;
  bool capture_reply;
  curl_xferinfo_callback progress_callback;
} CCurlTransferOptions;

CURLcode ccurl_transfer(const char *url, const char *username,
                        const char *password, const char *ca_file,
                        const char *known_hosts_file, bool require_tls,
                        CCurlOperation operation,
                        curl_write_callback write_callback, void *write_context,
                        const void *upload_data, size_t upload_size,
                        CCurlTransferOptions options);

#endif
