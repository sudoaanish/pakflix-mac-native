#import "PFMediaSecurity.h"
#import <mpv/client.h>
BOOL PFIsGatewayURL(NSString *address) {
    NSURLComponents *u = [NSURLComponents componentsWithString:address];
    NSArray *p = [u.percentEncodedPath componentsSeparatedByString:@"/"];
    NSCharacterSet *hex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    return [u.scheme isEqual:@"http"] && [u.host isEqual:@"127.0.0.1"] && u.port.intValue > 0 && u.port.intValue <= 65535 &&
        !u.user && !u.password && !u.query && !u.fragment && p.count == 3 && [p[1] length] == 64 &&
        [p[1] rangeOfCharacterFromSet:hex].location == NSNotFound && [p[2] length] > 0 && [u.percentEncodedPath rangeOfString:@"%"].location == NSNotFound;
}
BOOL PFConfigureSecureMedia(void *handle) {
    mpv_handle *h = handle;
    const char *options[][2] = {
        {"config","no"},{"load-scripts","no"},{"ytdl","no"},{"cookies","no"},
        {"access-references","no"},{"autoload-files","no"},{"sub-auto","no"},{"audio-file-auto","no"},
        {"load-unsafe-playlists","no"},{"prefetch-playlist","no"},{"demuxer","lavf"},
        {"demuxer-lavf-allow-mimetype","no"},{"http-header-fields",""},{"referrer",""},{"user-agent","PAKFLIX Gateway Test"},
        {"stream-lavf-o","protocol_whitelist=%15%http,tcp,crypto,http_proxy="},
        {"demuxer-lavf-o","protocol_whitelist=%15%http,tcp,crypto,http_proxy=,format_whitelist=%46%hls,mov,matroska,mpegts,aac,webvtt,ass,srt,mp3,enable_drefs=0,use_absolute_path=0"}
    };
    for (unsigned i=0;i<sizeof(options)/sizeof(options[0]);i++)
        if (mpv_set_option_string(h,options[i][0],options[i][1]) < 0) return NO;
    return YES;
}
BOOL PFResetSecureMedia(void *handle, NSString *demuxer) {
    mpv_handle *h = handle;
    if (![@[@"mov",@"matroska",@"mpegts",@"hls",@"mp3"] containsObject:demuxer]) return NO;
    const char *clear[][2] = {{"http-header-fields",""},{"referrer",""},{"cookies","no"},
        {"stream-lavf-o","protocol_whitelist=%15%http,tcp,crypto,http_proxy="},
        {"demuxer-lavf-o","protocol_whitelist=%15%http,tcp,crypto,http_proxy=,format_whitelist=%46%hls,mov,matroska,mpegts,aac,webvtt,ass,srt,mp3,enable_drefs=0,use_absolute_path=0"}};
    for (unsigned i=0;i<sizeof(clear)/sizeof(clear[0]);i++)
        if (mpv_set_property_string(h,clear[i][0],clear[i][1]) < 0) return NO;
    // HLS needs nested I/O; every manifest reference is first rewritten by the
    // gateway. Direct containers never receive permission for reference files.
    if (mpv_set_property_string(h,"access-references",[demuxer isEqual:@"hls"] ? "yes" : "no") < 0) return NO;
    return mpv_set_property_string(h,"demuxer-lavf-format",demuxer.UTF8String) >= 0;
}
