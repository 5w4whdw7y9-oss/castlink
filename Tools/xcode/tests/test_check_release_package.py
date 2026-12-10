# [裁:CarPlay同机 开始]
"""Tools/xcode/check-release-package.sh：发布之前查安装包里有没有配件证书、签名的描述文件。

拿临时目录里现造的假安装包跑（目录的和 zip 的各一种）。假的「私钥」是 97 个按公式填的字节，没有一个字节来自真证书。
跑法：python3 -B -m unittest discover -s Tools/xcode/tests
"""

import os
import shutil
import subprocess
import tempfile
import unittest
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.normpath(os.path.join(HERE, "..", "check-release-package.sh"))
FAKE_KEY = bytes([0x04]) + bytes((index * 7 + 3) % 256 for index in range(96))


class CheckReleasePackage(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.mkdtemp(prefix="release-check-")
        self.addCleanup(shutil.rmtree, self.scratch, True)
        self.app = os.path.join(self.scratch, "Payload", "CastLink.app")
        os.makedirs(os.path.join(self.app, "Frameworks"))
        self.put("Info.plist", b"<plist/>")
        self.put("CastLink", b"\xcf\xfa\xed\xfe" + bytes(200))
        self.put("Frameworks/libswiftCore.dylib", bytes(97))

    def put(self, relative, content):
        path = os.path.join(self.app, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as handle:
            handle.write(content)

    def check(self, path):
        done = subprocess.run([SCRIPT, path], capture_output=True, timeout=60)
        return done.returncode, done.stdout.decode("utf-8", "replace") + done.stderr.decode("utf-8", "replace")

    def zipped(self):
        archive = os.path.join(self.scratch, "CastLink.ipa")
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as bundle:
            for folder, _, names in os.walk(os.path.join(self.scratch, "Payload")):
                for name in names:
                    full = os.path.join(folder, name)
                    bundle.write(full, os.path.relpath(full, self.scratch))
        return archive

    def both(self):
        """同一个假安装包，目录的样子和 .ipa 的样子各查一遍。"""
        return [("目录", self.check(self.app)), ("ipa", self.check(self.zipped()))]

    def test_a_package_without_any_of_it_passes(self):
        for kind, (code, said) in self.both():
            self.assertEqual(code, 0, (kind, said))
            self.assertIn("没有配件证书", said)
        # 外面再套一层（Payload、.xcarchive）也一样。
        self.assertEqual(self.check(self.scratch)[0], 0)
        self.assertEqual(self.check(self.app + "/")[0], 0, "路径末尾带斜杠")

    def test_the_identity_directory_is_refused_wherever_it_is(self):
        self.put("AccessoryIdentity/certificate.p7b", b"chain")
        self.put("AccessoryIdentity/leaf.cer", b"leaf")
        self.put("AccessoryIdentity/private.x963", FAKE_KEY)
        for kind, (code, said) in self.both():
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("AccessoryIdentity", said)
            self.assertIn("不能发布", said)
            self.assertIn("CASTLINK_EMBED_IDENTITY=NO", said)
        code, said = self.check(self.scratch)
        self.assertEqual(code, 1, "从 Payload 外面那一层查也查得到：" + said)

    def test_an_empty_identity_directory_is_refused_too(self):
        os.makedirs(os.path.join(self.app, "AccessoryIdentity"))
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)

    def test_identity_files_under_other_names_or_places_are_refused(self):
        for relative, content in [
            ("private.x963", FAKE_KEY), ("Resources/my-key.x963", b"x"), ("chain.p7b", b"x"),
            ("certificate.p7b", b"x"), ("Resources/leaf.cer", b"x"),
        ]:
            with self.subTest(relative):
                self.put(relative, content)
                for kind, (code, said) in self.both():
                    self.assertEqual(code, 1, (kind, said))
                    self.assertIn(os.path.basename(relative), said)
                os.remove(os.path.join(self.app, relative))
                self.assertEqual(self.check(self.app)[0], 0, "拿掉之后又过了")

    def test_upper_and_lower_case_make_no_difference(self):
        for relative in [
            "K.X963", "Resources/CHAIN.P7B", "accessoryidentity/readme.txt", "ACCESSORYIDENTITY/x",
            "Embedded.MobileProvision", "LEAF.CER",
        ]:
            with self.subTest(relative):
                self.put(relative, b"x")
                for kind, (code, said) in self.both():
                    self.assertEqual(code, 1, (kind, said))
                    self.assertIn(relative, said, "打出来的是原来的名字")
                shutil.rmtree(os.path.join(self.app, relative.split("/")[0]), ignore_errors=True)
                if os.path.isfile(os.path.join(self.app, relative)):
                    os.remove(os.path.join(self.app, relative))
                self.assertEqual(self.check(self.app)[0], 0, "拿掉之后又过了")

    def test_a_renamed_private_key_is_recognised_by_its_shape_in_a_directory(self):
        self.put("Resources/data.bin", FAKE_KEY)
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)
        self.assertIn("Resources/data.bin", said)
        self.assertIn("97 字节", said)
        # 同样 97 字节、不是 0x04 开头的不算（setUp 里那个 dylib 就是）；长一个字节的也不算。
        self.put("Resources/data.bin", FAKE_KEY + b"\x00")
        self.assertEqual(self.check(self.app)[0], 0)

    def test_a_signed_build_is_refused_for_its_provisioning_profile(self):
        self.put("embedded.mobileprovision", b"<profile/>")
        for kind, (code, said) in self.both():
            self.assertEqual(code, 1, (kind, said))
            self.assertIn("embedded.mobileprovision", said)
            self.assertIn("描述文件", said)
            # 说清为什么拦、该拿哪一份。
            self.assertIn("账号", said)
            self.assertIn("不是给自己手机装的那一份", said)

    def test_what_it_says_never_includes_file_contents(self):
        secret = b"TOP-SECRET-CHAIN-BYTES"
        self.put("AccessoryIdentity/certificate.p7b", secret)
        self.put("AccessoryIdentity/private.x963", FAKE_KEY)
        for kind, (code, said) in self.both():
            self.assertEqual(code, 1)
            self.assertNotIn(secret.decode(), said, kind)
            self.assertNotIn(FAKE_KEY[1:9].hex(), said.replace(" ", ""), kind)

    def test_a_path_it_cannot_look_into_is_an_error_not_a_pass(self):
        code, said = self.check(os.path.join(self.scratch, "没有这个包.ipa"))
        self.assertEqual(code, 2, said)
        not_a_zip = os.path.join(self.scratch, "CastLink.ipa")
        with open(not_a_zip, "wb") as handle:
            handle.write(b"this is not a zip")
        code, said = self.check(not_a_zip)
        self.assertEqual(code, 2, said)
        self.assertEqual(subprocess.run([SCRIPT], capture_output=True).returncode, 2, "没给路径")
        self.assertEqual(subprocess.run([SCRIPT, ""], capture_output=True).returncode, 2, "给了空的路径")

    def test_a_place_with_no_files_in_it_is_an_error_not_a_pass(self):
        # 路径指错了地方（一个空目录）：什么都没查，不能说「里面没有配件证书」。
        wrong = os.path.join(self.scratch, "指错了的地方")
        os.makedirs(wrong)
        code, said = self.check(wrong)
        self.assertEqual(code, 2, said)
        self.assertIn("一个文件都没有", said)
        self.assertNotIn("没有配件证书", said)
        # 只有空目录、没有一个文件的也一样；目录的样子和 zip 的样子都算。
        os.makedirs(os.path.join(wrong, "Payload", "CastLink.app"))
        code, said = self.check(wrong)
        self.assertEqual(code, 2, said)
        archive = os.path.join(self.scratch, "empty-folders.zip")
        with zipfile.ZipFile(archive, "w") as bundle:
            bundle.writestr("Payload/", b"")
            bundle.writestr("Payload/CastLink.app/", b"")
        code, said = self.check(archive)
        self.assertEqual(code, 2, said)
        self.assertNotIn("没有配件证书", said)
        # 空的证书目录本身就是查出来的东西（1），不是「没有东西可查」。
        os.makedirs(os.path.join(wrong, "AccessoryIdentity"))
        self.assertEqual(self.check(wrong)[0], 1)

    def locked(self, relative):
        """把包里的一个目录或文件变成读不进去的（用例收场时放开，好让临时目录删得掉）。"""
        path = os.path.join(self.app, relative)
        mode = os.stat(path).st_mode
        os.chmod(path, 0)
        self.addCleanup(os.chmod, path, mode)
        return path, mode

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_a_folder_it_cannot_read_is_an_error_not_a_pass(self):
        self.put("Hidden/data.bin", FAKE_KEY)
        hidden, mode = self.locked("Hidden")
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertIn("读不进去", said)
        self.assertIn("Hidden", said)
        self.assertIn("没有查全", said)
        self.assertNotIn("没有配件证书", said)
        # 列得出名字、进不去的（只有读的权限）也一样。
        os.chmod(hidden, 0o400)
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        # 放开之后，里面那个样子像私钥的查得到。
        os.chmod(hidden, mode)
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)
        self.assertIn("Hidden/data.bin", said)

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_a_key_sized_file_it_cannot_read_is_an_error_not_a_pass(self):
        # 97 字节的文件要看头一个字节才知道是不是私钥；读不了就是没看，不能当成不是。
        self.put("Resources/data.bin", FAKE_KEY)
        self.locked("Resources/data.bin")
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertIn("Resources/data.bin", said)
        self.assertNotIn("没有配件证书", said)
        self.assertNotIn(FAKE_KEY[1:9].hex(), said.replace(" ", ""))

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_what_was_found_still_refuses_when_part_could_not_be_read(self):
        self.put("embedded.mobileprovision", b"<profile/>")
        self.put("Hidden/x", b"x")
        self.locked("Hidden")
        code, said = self.check(self.app)
        self.assertEqual(code, 1, said)
        self.assertIn("描述文件", said)
        self.assertIn("Hidden", said, "没查到的那一截也说出来")

    @unittest.skipIf(os.geteuid() == 0, "root 什么都读得进去，摆不出读不进去的情形")
    def test_the_package_folder_itself_being_unreadable_is_an_error(self):
        os.chmod(self.app, 0)
        self.addCleanup(os.chmod, self.app, 0o700)
        code, said = self.check(self.app)
        self.assertEqual(code, 2, said)
        self.assertNotIn("没有配件证书", said)


if __name__ == "__main__":
    unittest.main()
# [裁:CarPlay同机 结束]
