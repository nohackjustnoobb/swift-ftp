#include "CCurl.h"
#include <pthread.h>
#include <string.h>

static pthread_once_t initialize_once = PTHREAD_ONCE_INIT;
static CURLcode initialization_result;

static void initialize_curl(void) {
  initialization_result = curl_global_init(CURL_GLOBAL_DEFAULT);
}

struct Upload {
  const unsigned char *data;
  size_t remaining;
};

static size_t read_upload(char *buffer, size_t size, size_t count,
                          void *context) {
  struct Upload *upload = context;
  size_t length = size * count;
  if (length > upload->remaining)
    length = upload->remaining;
  if (length > 0) {
    memcpy(buffer, upload->data, length);
    upload->data += length;
    upload->remaining -= length;
  }
  return length;
}

CURLcode ccurl_transfer(const char *url, const char *username,
                        const char *password, const char *ca_file,
                        const char *known_hosts_file, bool require_tls,
                        CCurlOperation operation,
                        curl_write_callback write_callback, void *write_context,
                        const void *upload_data, size_t upload_size,
                        CCurlTransferOptions options) {
  if (pthread_once(&initialize_once, initialize_curl) != 0)
    return CURLE_FAILED_INIT;
  if (initialization_result != CURLE_OK)
    return initialization_result;

  CURL *curl = curl_easy_init();
  if (!curl)
    return CURLE_FAILED_INIT;

  CURLcode result;
  struct Upload upload = {upload_data, upload_size};

#define SET_OPTION(option, value)                                              \
  do {                                                                         \
    result = curl_easy_setopt(curl, option, value);                            \
    if (result != CURLE_OK)                                                    \
      goto cleanup;                                                            \
  } while (0)

  SET_OPTION(CURLOPT_URL, url);
  SET_OPTION(CURLOPT_PROTOCOLS_STR, "ftp,ftps,sftp");
  SET_OPTION(CURLOPT_NOSIGNAL, 1L);
  SET_OPTION(CURLOPT_CONNECTTIMEOUT, 15L);
  SET_OPTION(CURLOPT_WRITEFUNCTION, write_callback);
  SET_OPTION(CURLOPT_WRITEDATA, write_context);

  if (username)
    SET_OPTION(CURLOPT_USERNAME, username);
  if (password)
    SET_OPTION(CURLOPT_PASSWORD, password);
  if (require_tls)
    SET_OPTION(CURLOPT_USE_SSL, CURLUSESSL_ALL);
  if (ca_file)
    SET_OPTION(CURLOPT_CAINFO, ca_file);
  if (known_hosts_file)
    SET_OPTION(CURLOPT_SSH_KNOWNHOSTS, known_hosts_file);

  if (options.commands) {
    SET_OPTION(CURLOPT_QUOTE, options.commands);
    SET_OPTION(CURLOPT_NOBODY, 1L);
  }
  if (options.capture_reply) {
    SET_OPTION(CURLOPT_HEADERFUNCTION, write_callback);
    SET_OPTION(CURLOPT_HEADERDATA, write_context);
  }
  if (options.file_info) {
    SET_OPTION(CURLOPT_NOBODY, 1L);
    SET_OPTION(CURLOPT_FILETIME, 1L);
  }
  if (options.progress_callback) {
    SET_OPTION(CURLOPT_XFERINFOFUNCTION, options.progress_callback);
    SET_OPTION(CURLOPT_XFERINFODATA, write_context);
    SET_OPTION(CURLOPT_NOPROGRESS, 0L);
  }
  if (options.offset)
    SET_OPTION(CURLOPT_RESUME_FROM_LARGE, options.offset);

  if (operation == CCURL_LIST)
    SET_OPTION(CURLOPT_DIRLISTONLY, 1L);
  if (operation == CCURL_LIST_DETAILS)
    SET_OPTION(CURLOPT_CUSTOMREQUEST, "MLSD");
  if (operation == CCURL_UPLOAD) {
    SET_OPTION(CURLOPT_UPLOAD, 1L);
    SET_OPTION(CURLOPT_READFUNCTION, read_upload);
    SET_OPTION(CURLOPT_READDATA, &upload);
    SET_OPTION(CURLOPT_INFILESIZE_LARGE, (curl_off_t)upload_size);
  }

#undef SET_OPTION

  result = curl_easy_perform(curl);
  if (result == CURLE_OK && options.file_info) {
    result = curl_easy_getinfo(curl, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T,
                               &options.file_info->size);
    if (result == CURLE_OK)
      result = curl_easy_getinfo(curl, CURLINFO_FILETIME_T,
                                 &options.file_info->modification_time);
  }

cleanup:
  curl_easy_cleanup(curl);
  return result;
}
