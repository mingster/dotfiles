fleet-watch records a worker as ended when its task completed, not when a later pass noticed, so a 5 minute worker whose terminal stayed open is no longer reported as a 50 minute long run (#3434).
