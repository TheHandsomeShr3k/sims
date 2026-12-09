#!/usr/bin/env python3
"""Exercise the shipped local-profile initializer with isolated macOS files."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
source = (ROOT / "SimsCompat.m").read_text()
begin = source.index("static NSString *sc_profile_path(void)")
end = source.index("// Only the main-thread owner stages/publishes", begin)
implementation = source[begin:end]
prefix = r'''
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
static NSString *fixtureHome;
#define NSHomeDirectory() fixtureHome
#define CHECK(x) do { if(!(x)) {fprintf(stderr,"failure line %d\n",__LINE__);return 1;} } while(0)
'''
test = r'''
int main(int argc,char **argv) { @autoreleasepool {
    CHECK(argc==2);fixtureHome=[NSString stringWithUTF8String:argv[1]];
    CHECK(!sc_profile_seed_bundled(nil));
    CHECK(!sc_profile_seed_bundled(@"\n\t"));
    CHECK(!sc_profile_seed_bundled(@"Bad\nName"));
    CHECK(!sc_profile_seed_bundled(@42));
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:sc_profile_path()]);
    CHECK(sc_profile_seed_bundled(@"  Bu\u0308rak  "));
    NSDictionary *first=sc_profile_load();
    CHECK([first[@"display_name"] isEqual:@"Bürak"]);
    CHECK([first[@"kind"] isEqual:@"local"]);
    CHECK([[NSUUID alloc]initWithUUIDString:first[@"local_instance_uuid"]]);
    struct stat before,after;CHECK(lstat(sc_profile_path().fileSystemRepresentation,&before)==0);
    CHECK((before.st_mode&0777)==0600 && before.st_nlink==1);
    NSData *bytes=[NSData dataWithContentsOfFile:sc_profile_path()];
    CHECK(!sc_profile_seed_bundled(@"Different"));
    CHECK([bytes isEqual:[NSData dataWithContentsOfFile:sc_profile_path()]]);
    CHECK(lstat(sc_profile_path().fileSystemRepresentation,&after)==0 && before.st_ino==after.st_ino);
    CHECK([@"malformed existing profile" writeToFile:sc_profile_path() atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK(!sc_profile_seed_bundled(@"Replacement"));
    CHECK([[NSString stringWithContentsOfFile:sc_profile_path() encoding:NSUTF8StringEncoding error:NULL] isEqual:@"malformed existing profile"]);
    CHECK(unlink(sc_profile_path().fileSystemRepresentation)==0);
    NSString *foreign=[fixtureHome stringByAppendingPathComponent:@"foreign"];
    CHECK([@"keep" writeToFile:foreign atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK(symlink(foreign.fileSystemRepresentation,sc_profile_path().fileSystemRepresentation)==0);
    CHECK(!sc_profile_seed_bundled(@"Replacement"));
    CHECK([[NSString stringWithContentsOfFile:foreign encoding:NSUTF8StringEncoding error:NULL] isEqual:@"keep"]);
    CHECK(unlink(sc_profile_path().fileSystemRepresentation)==0);
    CHECK(symlink("missing",sc_profile_path().fileSystemRepresentation)==0);
    CHECK(!sc_profile_seed_bundled(@"Replacement"));
    CHECK(lstat(sc_profile_path().fileSystemRepresentation,&after)==0 && S_ISLNK(after.st_mode));
    NSArray *siblings=[NSFileManager.defaultManager contentsOfDirectoryAtPath:sc_profile_path().stringByDeletingLastPathComponent error:NULL];
    CHECK(siblings.count==1 && [siblings.firstObject isEqual:@"profile.json"]);
    puts("PASS: invalid names, normalized initial name, saved profile preservation, corrupt profile preservation, links, staging cleanup");
    return 0;
}}
'''
with tempfile.TemporaryDirectory(prefix="sims-profile-seed-") as temporary:
    folder = Path(temporary)
    unit = folder / "seed.m"
    unit.write_text(prefix + implementation + test)
    binary = folder / "seed"
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
                    "-fsanitize=address,undefined", "-framework", "Foundation", str(unit), "-o", str(binary)], check=True)
    subprocess.run([str(binary), str(folder / "home")], check=True)
