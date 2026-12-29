# Cut

Cut là app macOS để rút gọn video nói chuyện và chèn phụ đề tiếng Việt từng từ. Bản thử nghiệm chạy trên Mac Apple Silicon với macOS 15 trở lên. Mô hình nhận dạng, mô hình phát hiện lời thoại và từ điển đã có trong `Cut.app`.

## Dùng thử

1. Mở `Cut.app` trong Finder. Trong **Projects**, bấm ô **New Project** để mở trình dựng, rồi chọn hoặc kéo thả video vào khung xem trước. Bấm ảnh đại diện của một dự án đã lưu để dựng tiếp. Cut tự lưu bản dựng cùng bản sao video và nhạc trong `~/Movies/Cut Projects`.
2. Cut mở tab **Captions** và tự tìm lời thoại tiếng Việt trong nền. Bạn vẫn có thể xem và dựng video trong lúc đó.
3. Trong tab **Captions**, bấm mốc `mm:ss` để chọn một dòng, đưa vạch phát tới vị trí đó và cuộn timeline nếu cần. Giữ **Shift** khi bấm mốc khác để chọn cả dải. Bấm **Delete** để cắt phần hình và tiếng tương ứng, hoặc dùng thùng rác để cắt riêng một dòng. **⌘Z** phục hồi đoạn vừa bỏ. Bạn cũng có thể sửa chữ từng dòng.
4. Bấm **Apply Captions** để hiện chữ xem trước và chèn chữ khi xuất MP4. Sau khi áp, nút đổi thành **Remove Captions** để gỡ toàn bộ chữ khỏi video; danh sách chữ vẫn còn để áp lại. Mỗi video mới bắt đầu với chữ tắt. Trong **Style**, chọn **Bold Outline**, **Yellow Outline**, **Shadow**, **Pop** hoặc **Slide Up**.
5. Trong tab **Video**, chọn ngưỡng rồi bấm **Trim Pauses**. Cut giữ 180 ms ở mỗi mép và báo số giây đã bỏ khỏi video gốc. Với video mẫu, ngưỡng **0.45 s** sẽ cho thấy các điểm cắt.
6. Chọn **Fill** để cắt theo tâm hoặc **Fit** để giữ toàn bộ hình. Bấm **Export**, nhập tên và tag Finder nếu cần, chọn thư mục và các cỡ muốn xuất. Cut luôn lưu MP4 vào thư mục đã chọn và thêm kích thước vào tên tệp khi xuất nhiều cỡ. Có thể chuẩn bị đăng YouTube và Spotify trong cùng lượt xuất. MP4 dùng H.264, AAC khi có âm thanh và 30 fps. Video 24 hoặc 25 fps, như bản ghi Zoom, giữ nguyên tốc độ khi không có phụ đề từng chữ.

- Trong **Projects**, dùng các nút trên thẻ hoặc bấm chuột phải để đổi tên, tạo bản sao độc lập hoặc xóa dự án. Khi đổi tên, nhấn **Return** để lưu, **Esc** để hủy, hoặc để trống để dùng lại tên tự động.
- **Move to Trash** chuyển thư mục dự án, các bản quay gốc còn khớp và chỉ thuộc dự án đó, cùng các tệp xuất đã ghi nhận còn nguyên vào Thùng rác. Có thể khôi phục chúng từ Thùng rác.

Trong tab **Filters**, chọn **Black and White**, **Vintage Film**, **Western**, **Sunset** hoặc **Original**. Kiểu màu áp dụng cho toàn bộ video và có hiệu lực khi xem trước lẫn khi xuất MP4.

Trong tab **Presets**, nhập tên và bấm **Save Preset** để lưu khung xuất, kiểu phụ đề, bộ lọc, ngưỡng cắt khoảng dừng và cách đặt nhạc đang dùng. Mở video khác rồi bấm **Apply** để dùng lại mẫu. Các đoạn cắt thủ công và lời thoại thuộc về video đang dựng. Mẫu dùng các tệp nhạc trong thư viện khi được áp dụng.

| Khung | Kích thước |
| --- | --- |
| Dọc 9:16 | 1080 × 1920, 720 × 1280 |
| Vuông 1:1 | 1080 × 1080 |
| Dọc 4:5 | 1080 × 1350 |
| Ngang 16:9 (YouTube) | 1920 × 1080 |

Trong hộp **Export**, 720 × 1280 chỉ hiện khi dự án đang dùng cỡ đó.

**9:16** là lựa chọn trong Cut dành cho Facebook Reels, TikTok và YouTube Shorts. Video được xử lý trên máy. Bản app thử nghiệm được ký cục bộ.

Trong **Captions → Style**, chọn **Sentence** để hiện cả câu mờ rồi làm sáng từng từ theo giọng đọc. Kiểu này hiện dấu câu, chia câu dài thành các đoạn vừa khung và bắt đầu câu mới tại điểm cắt. Video thường mới mở mặc định dùng **Bold Outline**.

## Timeline và nhạc nền

- Timeline trải hết chiều ngang cửa sổ. Cuộn bánh xe chuột trên timeline để dịch ngang. Kéo vạch phát hoặc rê trên thước thời gian để tới mốc cần chỉnh. Chụm hoặc tách hai ngón tay trên timeline để thu phóng. Tab **Video** có thêm lựa chọn **Fit**, **2×** và **4×**.
- Bấm biểu tượng film ở đầu timeline rồi chọn **Show Clip Titles** nếu muốn hiện tên clip. Mặc định Cut ẩn tên clip trên timeline.
- Đặt vạch phát rồi bấm **C** để chia. Bấm vào đoạn cần bỏ rồi bấm **D** để xóa. **⌘Z** hoàn tác và **⇧⌘Z** làm lại. Cut dồn các đoạn còn lại và tính lại mốc phụ đề theo video đã cắt.
- **Combine Clips** (**⌥G**) gom Track 1 thành một clip để chia, kéo hoặc xóa. **Separate Clips** (**⌥⇧G**) hiện lại các đoạn bên trong. **Trim Pauses** tự gom các đoạn do cắt khoảng dừng tạo ra. Đổi ngưỡng sẽ tính lại từ nguồn và giữ các đoạn đã chia, di chuyển, xóa hoặc chèn bằng tay.
- Kéo clip trên **Track 1** để đổi thứ tự. Thả clip vào đầu, giữa hoặc cuối track để các đoạn tự dồn sát nhau. Bạn có thể kéo bản ghi từ **Track 2** vào **Track 1** để chèn vào bản dựng.
- Bấm đúp biểu tượng nốt nhạc trên timeline để mở thư viện trong tab **Audio**. Tìm theo tên bài và bấm nút phát để nghe thử. Nút ngôi sao cạnh ô tìm kiếm mở danh sách yêu thích. Mỗi dòng hiện thời lượng bài. Nút phát, tạm dừng, tua và đóng nằm ngay trên dòng của bài đang nghe.
- Nút chèn đặt bài từ giây 0 ở mức 20% và lặp đến hết track video. Chọn bài mới sẽ thay phần nhạc nền đang có, và **⌘Z** sẽ khôi phục.
- Kéo đoạn nhạc trên track có biểu tượng nốt nhạc để đổi mốc. Bấm vào đoạn nhạc để mở tab **Audio** và chỉnh âm lượng riêng. Biểu tượng **Play with video** trên dòng đang nghe thử cho phát bài cùng video. Bài chưa chèn chỉ phát thử. Bản xuất MP4 dùng các đoạn nhạc trên timeline.
- Bấm biểu tượng thư mục có dấu cộng hoặc **Add Music…** để chọn một hay nhiều tệp âm thanh trên máy, hoặc kéo thả tệp vào danh sách. Cut giữ bản sao trong `~/Library/Application Support/Cut/Music` để dùng lại. Các đoạn nhạc đặt theo mốc thời gian của bản dựng và được giới hạn theo độ dài video khi xuất.

Bấm chuột phải vào một bài và chọn **Remove from Library** để bỏ bài khỏi danh sách và chuyển bản lưu trong Cut vào Thùng rác. Bản dựng đang mở dùng bản sao tạm của những bài đã chèn.

## Ghi hình

- Bấm nút ghi hoặc **⌘5** để mở thanh ghi. Cửa sổ Cut ẩn đi trong lúc ghi và hiện lại khi có bản ghi.
- **Screen** ghi cả màn hình, **App** ghi một ứng dụng, **Webcam** ghi webcam, **Both** ghi màn hình kèm webcam.
- Trong **App**, chọn ứng dụng như Zalo hoặc WhatsApp. Kéo trên cửa sổ để chọn vùng, hoặc bấm một lần để ghi cả ứng dụng. Khung ghi bám theo cửa sổ khi cửa sổ di chuyển. Khi ghi cả ứng dụng, cửa sổ cuộc gọi mở sau cũng được ghi. Nếu cửa sổ có vùng đã chọn bị đóng trước khi ghi, Cut yêu cầu chọn lại.
- **Microphone** ghi tiếng của bạn. **System Audio** ghi mọi âm thanh máy đang phát, gồm tiếng người bên kia, cả khi đeo tai nghe. Tiếng từ ứng dụng khác cũng có trong bản ghi, nên tắt nhạc và thông báo khi cần.
- Mở **Settings** bằng **⌘,** để đổi phím tắt, kích thước tối đa, tốc độ khung hình và cách ghi.

Hãy báo cho người tham gia trước khi ghi cuộc gọi.

## Giọng nói

- Bấm biểu tượng sóng âm hoặc **⌘6** để mở **Voice**. Lần đầu, bấm **Download** để tải bộ đọc giọng (khoảng 3,3 GB, chiếm khoảng 3,8 GB trên máy). Sau đó Cut đọc hoàn toàn trên máy, không gửi giọng hay văn bản đi đâu.
- Bấm **Record** rồi đọc đoạn mẫu, hoặc chọn **Choose File…** để lấy giọng từ tệp âm thanh hay video. Cut dùng tối đa 20 giây, tự chọn đoạn có nhiều lời nhất, giảm tiếng ồn nền rồi ghi lại lời. Sửa những chữ Cut nghe sai, rồi bấm **Save Voice**.
- Dán văn bản rồi bấm **Create Audio** hoặc **⌘↩**. **Podcast Pace** (mặc định) đọc chậm hơn khoảng 8% và nghỉ lâu hơn giữa các câu để người nghe kịp cảm câu chữ; chọn **Normal Pace** để đọc như nói thường. Tệp MP3 hoặc WAV nằm trong `~/Movies/Cut Voice`. Trong lúc đọc, cửa sổ hiện số phần trăm và thời gian còn lại; máy không tự ngủ. Bấm phát để nghe và kéo thanh thời gian để tua, bấm thùng rác để bỏ tệp vào Thùng rác. Khi đang dựng video, bấm dấu cộng để đặt giọng đọc vào chỗ trống gần vạch phát trên track nhạc.
- Danh sách tệp nằm bên trái, ô soạn thảo bên phải. Kéo vạch ngăn để đổi độ rộng danh sách. Dùng **⌘−** và **⌘+** (hoặc **⌘=**) để đổi cỡ chữ, **⌘0** để về 18 pt. Cut nhớ độ rộng danh sách và cỡ chữ.
- Cut nghe lại từng đoạn vừa đọc, đoạn nào thiếu hoặc thừa chữ thì đọc lại. Sau đó Cut chỉnh độ sáng theo giọng mẫu, tăng độ to gần mức podcast (−16 LUFS) và giữ tiếng nền nhẹ ở chỗ nghỉ. Biểu tượng cảm xúc được bỏ qua.
- Trong lúc đọc, Cut cần khoảng 4,5 GB RAM và trả lại ngay khi xong. Máy 8 GB nên đóng bớt ứng dụng nặng.
- Chỉ tạo giọng của chính bạn hoặc của người đã đồng ý.

Bộ đọc dùng [VoxCPM2](https://github.com/OpenBMB/VoxCPM) ([bản 8-bit](https://huggingface.co/mlx-community/VoxCPM2-8bit), giấy phép Apache-2.0) chạy trên GPU của máy bằng [mlx-audio](https://github.com/Blaizzy/mlx-audio). `Resources/Voice/setup.sh` ghim phiên bản và kiểm tra SHA-256 của mọi tệp tải về.

## Podcast

- Trong **Voice**, bấm biểu tượng người đang nói ở một bản đọc. Hoặc bấm **⌘7**, hay thả một tệp âm thanh vào khung xem trước.
- Bấm hoặc thả ảnh vào **Avatar** và **Picture**. Cut tìm khuôn mặt, cắt avatar thành hình tròn và dùng Picture làm nền. Hai ảnh được giữ lại cho lần sau.
- Sóng quanh avatar vẽ từ chính âm thanh: vạch thấp ở dưới là giọng trầm, càng lên trên càng cao. Bấm phát để xem trước.
- Chọn cỡ 16:9 cho YouTube (1920 × 1080, mặc định), 9:16 cho Shorts, TikTok và Reels, 1:1 hoặc 4:5, rồi bấm **Create Video** hoặc **⌘↩** để mở trên timeline.
- Timeline của podcast có thêm track hình nền và track giọng đọc. Bấm track trống để chọn tệp, hoặc thả tệp vào. Bấm biểu tượng cuộn phim hay sóng âm ở đầu track để chọn giọng từ danh sách bản đọc. Bấm một mục rồi nhấn **D** hay **Delete** để xóa. Thay giọng thì sóng và phụ đề được làm lại, còn hình và nhạc giữ nguyên.
- Kéo avatar trong khung xem để đổi chỗ, kéo chấm trắng ở góc để đổi cỡ. Mặc định của video ngang 16:9 và bìa YouTube là 70%, còn các khổ khác là 100%. Podcast mới dùng cỡ mặc định theo khổ và nhớ mẫu, vị trí cùng số tập lần trước. Đổi mẫu hoặc bấm nút đặt lại trong **Video** sẽ trả avatar về mặc định.
- Trước khi đọc văn bản, Cut dò các chữ bị dính (như "cáochuyên") hoặc gõ sai, cho xem lại rồi mới tạo âm thanh. Chữ viết đúng chính tả nhưng dùng sai nghĩa thì không dò được.
- Tab **Video** có mười hai mẫu nền tĩnh gồm Plain, Studio, Rings, Sea, Dots, Horizon, Beam, Dune, Space, Lake, Tree và Boat. Ảnh riêng sẽ thay nền của mẫu. Vị trí và cỡ avatar mặc định giống nhau giữa các mẫu cùng khổ.
- Nhập **Episode** và **Title** để đặt chữ vào mẫu. Chữ tự thu nhỏ cho vừa. Khổ 9:16, 4:5 và 1:1 căn giữa từng dòng tiêu đề và cả cụm micro với số tập. Nếu bỏ trống số tập, micro nằm giữa. Khổ 16:9 giữ chữ căn trái và đặt micro ở góc khi cả hai ô đều trống.
- Podcast mới mặc định dùng **Sentence**. Khi áp phụ đề, avatar và tiêu đề trong video thu nhỏ và dịch lên để chừa chỗ cho câu bên dưới. Ảnh bìa YouTube, Spotify và ảnh thẻ dự án giữ cỡ đầy đủ. Dự án lưu kiểu đã chọn kể cả khi thay giọng hoặc hình nền. Áp preset sẽ dùng kiểu của preset.
- Thêm phụ đề, nhạc rồi bấm **Export** để xuất MP4.
- Trong **Export**, Spotify được chọn sẵn, YouTube cũng vậy nếu đã nối kênh. Bấm **Connections…** để nối kênh. Sau khi xuất, Cut mở từng bảng theo thứ tự YouTube rồi Spotify. Bấm **Upload** để tải lên YouTube hoặc **Skip** để bỏ qua và sang Spotify. Cut chọn sẵn video 16:9 nếu có và cho chọn chương trình podcast đã tạo trong YouTube Studio.
- Khi xuất podcast, Cut lưu hai ảnh bìa (avatar tĩnh, không có sóng âm) vào **Downloads**: ảnh 16:9 cho YouTube và ảnh vuông 3000 × 3000 cho Spotify. Khi đăng video ngang lên YouTube, Cut tự đặt ảnh 16:9 làm thumbnail. YouTube chỉ nhận thumbnail riêng nếu kênh đã xác minh số điện thoại.
- Trong bảng Spotify, bấm **Open Spotify** để Cut lưu M4A, chép tên tập và mở trang đăng. Cut chọn tệp M4A trong Finder để anh kéo vào trang. Nếu không lưu M4A, Finder hiện các video đã xuất. Apple Podcasts nhận tập mới nếu chương trình ở đó dùng link RSS của Spotify.

## Tiêu chuẩn kiểm thử

- Tạo video podcast từ hai tiếng bíp có mốc biết trước. Vạch sóng trong MP4 phải bật và tắt đúng lúc với âm thanh của MP4, lệch không quá 2 khung hình, kể cả sau khi cắt đoạn đầu.
- Thêm, xóa, hoàn tác và thay hình nền, giọng đọc của podcast, rồi mở lại dự án đã lưu.
- Đổi mẫu nền, chữ, chỗ và cỡ avatar ở bốn khổ hình. Avatar không ra ngoài hình và phụ đề không đè lên avatar ở vị trí của mẫu.
- Đo điểm ảnh để kiểm tra chữ và micro căn giữa ở khổ 9:16, 4:5 và 1:1, giữ lề trái ở 16:9. So hai khung hình của mỗi mẫu để xác nhận nền đứng yên khi sóng âm thay đổi.
- Chữ đầu mỗi câu phải hiện cách lúc bắt đầu tiếng không quá 0,2 giây. Phụ đề của dự án cũ được khớp lại giờ mà vẫn giữ chữ đã sửa.
- Tạo giọng từ mẫu của macOS, đọc ra MP3 và WAV rồi nhận dạng lại đúng từng từ, giá tiền và ngày. Bài thử này cần bộ đọc giọng đã tải trong cửa sổ **Voice**.
- Chia ở vạch phát, xóa đoạn giữa, giữ mốc phụ đề ở các đoạn còn lại và kiểm tra tín hiệu nhạc nền xuất hiện đúng vị trí cùng âm thanh gốc trong MP4.
- Đối chiếu đúng từng từ và dấu trên clip có 18 từ biết trước. Phần lời đối chiếu nằm trong bài kiểm thử, tách khỏi phần nhận dạng.
- Bỏ được một khoảng tiếng nền dài giữa hai cụm lời. Giữ đủ các từ ở hai bên điểm cắt và đồng bộ mốc phụ đề theo thời lượng mới.
- Giữ các khoảng nghỉ dưới ngưỡng, chuẩn hóa dấu Unicode, rà từ theo từ điển và ngữ cảnh, đánh dấu khi hai lượt nghe khác nhau.
- Kiểm tra codec, kích thước, tốc độ 30 fps và thời lượng thực tế của cả bốn cấu hình MP4. Kiểm tra pixel từ hai khung hình để xác nhận chữ trắng viền đen, nền video hiện quanh chữ và từng từ thay đổi theo thời gian.
- Giữ chiều xoay của video có metadata định hướng. Mở và xuất được tệp không có rãnh tiếng.
- Mở video Shorts thực tế, nhận dạng trực tiếp từ âm thanh. Bài thử đối chiếu câu mở đầu và lời chào cuối, kiểm tra có phụ đề xuyên suốt, rồi xuất bản 1080 × 1920 đã cắt và chèn chữ.
- Nghe riêng đoạn kết khi nhiều từ bị dồn vào một phần giây. Chỉ bỏ cụm từ thừa khi lượt nghe riêng xác nhận được lời nói ngay trước đó.

Sau khi đóng gói, chạy bộ kiểm thử từ thư mục repo. Máy cần FFmpeg và giọng tiếng Việt **Linh** của macOS để tạo mẫu lời thoại kiểm soát bằng lệnh `say`.

```bash
./Scripts/test.sh
```

Nếu có video dùng trong phép đối chiếu Shorts của `Tests/SelfTest.swift`, truyền đường dẫn video và đường dẫn tệp MP4 đầu ra vào lệnh trên để chạy thêm bài thử đó.

## Đóng gói lại

Trên Mac Apple Silicon chạy macOS 15 trở lên, cài Xcode Command Line Tools bằng `xcode-select --install` nếu cần. Chạy các lệnh sau từ thư mục repo.

```bash
./Scripts/prepare-engine.sh
./Scripts/build.sh
```

Lệnh đầu tải mã nguồn whisper.cpp 1.8.3, Whisper Large V3 Turbo và Silero VAD, sau đó kiểm tra SHA-256 và biên dịch bộ nhận dạng. Lệnh thứ hai tạo `Cut.app` trong thư mục này. Các bước này chỉ cần khi đóng gói lại từ mã nguồn.

Bộ nhận dạng dùng [whisper.cpp](https://github.com/ggml-org/whisper.cpp), [Whisper](https://github.com/openai/whisper) và [Silero VAD](https://github.com/snakers4/silero-vad). Cut rà dấu với dữ liệu [Hunspell tiếng Việt](https://github.com/1ec5/hunspell-vi). Thông báo giấy phép có trong tài nguyên của app.
