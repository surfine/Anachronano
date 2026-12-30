// SPDX-License-Identifier: MIT
#import "../../ios/modern_video.m"
int main(int argc, char **argv)
{
    @autoreleasepool {
        NSFileManager *fm=NSFileManager.defaultManager;
        NSString *root=[NSString stringWithUTF8String:argv[1]];
        NSString *uuid=@"abcdef98123456781234567812345678";
        NSString *gen=[root stringByAppendingPathComponent:[@"gen-" stringByAppendingString:uuid]];
        NSString *name=@"MOVIE.m4v";
        assert([fm createDirectoryAtPath:gen withIntermediateDirectories:YES attributes:nil error:NULL]);
        NSString *src=@"build/se/av/library/iTunes_Control/Music/F02/JZVI.m4v";
        assert([fm copyItemAtPath:src toPath:[gen stringByAppendingPathComponent:name] error:NULL]);
        NSString *path = [root stringByAppendingPathComponent:@"manifest"];
        NSData *before = [NSData dataWithContentsOfFile:path];
        assert(!appendMovie(root,uuid,@"Bad",@"missing.m4v"));
        assert(!before || [before isEqual:[NSData dataWithContentsOfFile:path]]);
        assert(appendMovie(root,uuid,@"Video '中文'",name));
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        assert([text containsString:@"/Music/F98/MOVIE.m4v"]);
        if (before) assert([text containsString:@"/Photos/Photo Database"] && [text containsString:@"FFFFFFFFFFFFFFFD.m4a"]);
        sqlite3 *db = NULL;
        NSString *file=[gen stringByAppendingPathComponent:@"Library.itdb"];
        assert(sqlite3_open_v2(file.fileSystemRepresentation,&db,SQLITE_OPEN_READONLY,NULL)==SQLITE_OK);
        sqlite3_stmt *q;
        assert(sqlite3_prepare_v2(db,"select sum(is_song),sum(is_movie),count(*) from item",-1,&q,NULL)==SQLITE_OK);
        assert(sqlite3_step(q)==SQLITE_ROW);
        assert(sqlite3_column_int(q,0)==(before?2:0) && sqlite3_column_int(q,1)==1 && sqlite3_column_int(q,2)==(before?3:1));
        sqlite3_finalize(q);
        sqlite3_close(db);
        puts(before?"PASS: movie + two songs + photo manifest":"PASS: movie with no previous media");
    }
}
