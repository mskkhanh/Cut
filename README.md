# Cut

Cut là app macOS để rút gọn video nói chuyện và chèn phụ đề tiếng Việt từng từ. Bản thử nghiệm chạy trên Mac Apple Silicon với macOS 15 trở lên. Mô hình nhận dạng, mô hình phát hiện lời thoại và từ điển đã có trong `Cut.app`.

## Dùng thử

1. Mở `Cut.app` trong Finder. Trong **Projects**, bấm ô **New Project** để mở trình dựng, rồi chọn hoặc kéo thả video vào khung xem trước. Bấm ảnh đại diện của một dự án đã lưu để dựng tiếp. Cut tự lưu bản dựng cùng bản sao video và nhạc trong `~/Movies/Cut Projects`.
2. Cut mở tab **Captions** và tự tìm lời thoại tiếng Việt trong nền. Bạn vẫn có thể xem và dựng video trong lúc đó.
3. Trong tab **Captions**, bấm mốc `mm:ss` để chọn một dòng, đưa vạch phát tới vị trí đó và cuộn timeline nếu cần. Giữ **Shift** khi bấm mốc khác để chọn cả dải. Bấm **Delete** để cắt phần hình và tiếng tương ứng, hoặc dùng thùng rác để cắt riêng một dòng. **⌘Z** phục hồi đoạn vừa bỏ. Bạn cũng có thể sửa chữ từng dòng.
4. Bấm **Apply Captions** để hiện chữ xem trước và chèn chữ khi xuất MP4. Nút biến mất sau khi áp. Mỗi video mới bắt đầu với chữ tắt. Trong **Style**, chọn **Bold Outline**, **Yellow Outline**, **Shadow**, **Pop** hoặc **Slide Up**.
5. Trong tab **Video**, chọn ngưỡng rồi bấm **Trim Pauses**. Cut giữ 180 ms ở mỗi mép và báo số giây đã bỏ khỏi video gốc. Với video mẫu, ngưỡng **0.45 s** sẽ cho thấy các điểm cắt.
6. Chọn **Fill** để cắt theo tâm hoặc **Fit** để giữ toàn bộ hình. Bấm **Export** ở góc phải, nhập tên và tag Finder nếu cần, chọn thư mục, rồi tick một hoặc nhiều kích thước. Cut thêm kích thước vào tên từng tệp khi xuất nhiều phiên bản. Cut báo tiến độ cả lượt rồi mở thư mục trong Finder. Bản xuất MP4 dùng H.264, AAC khi có âm thanh và 30 fps.

Trong tab **Filters**, chọn **Black and White**, **Vintage Film**, **Western**, **Sunset** hoặc **Original**. Kiểu màu áp dụng cho toàn bộ video và có hiệu lực khi xem trước lẫn khi xuất MP4.

Trong tab **Presets**, nhập tên và bấm **Save Preset** để lưu khung xuất, kiểu phụ đề, bộ lọc, ngưỡng cắt khoảng dừng và cách đặt nhạc đang dùng. Mở video khác rồi bấm **Apply** để dùng lại mẫu. Các đoạn cắt thủ công và lời thoại thuộc về video đang dựng. Mẫu dùng các tệp nhạc trong thư viện khi được áp dụng.

| Khung | Kích thước |
| --- | --- |
| Dọc 9:16 | 1080 × 1920, 720 × 1280 |
| Vuông 1:1 | 1080 × 1080 |
| Dọc 4:5 | 1080 × 1350 |

**9:16** là lựa chọn trong Cut dành cho Facebook Reels, TikTok và YouTube Shorts. Video được xử lý trên máy. Bản app thử nghiệm được ký cục bộ.

## Timeline và nhạc nền

- Timeline trải hết chiều ngang cửa sổ. Kéo vạch phát hoặc rê trên thước thời gian để tới mốc cần chỉnh. Chụm hoặc tách hai ngón tay trên timeline để thu phóng. Tab **Video** có thêm lựa chọn **Fit**, **2×** và **4×**.
- Bấm biểu tượng film ở đầu timeline rồi chọn **Show Clip Titles** nếu muốn hiện tên clip. Mặc định Cut ẩn tên clip trên timeline.
- Đặt vạch phát rồi bấm **C** để chia. Bấm vào đoạn cần bỏ rồi bấm **D** để xóa. **⌘Z** hoàn tác và **⇧⌘Z** làm lại. Cut dồn các đoạn còn lại và tính lại mốc phụ đề theo video đã cắt.
- Kéo clip trên **Track 1** để đổi thứ tự. Thả clip vào đầu, giữa hoặc cuối track để các đoạn tự dồn sát nhau. Bạn có thể kéo bản ghi từ **Track 2** vào **Track 1** để chèn vào bản dựng.
- Bấm đúp biểu tượng nốt nhạc trên timeline để mở thư viện trong tab **Audio**. Tìm tên bài hoặc nghệ sĩ, lọc theo nhóm, yêu thích hoặc đã tải và bấm nút phát trên một bài để nghe thử. Nút ngôi sao cạnh ô tìm kiếm mở danh sách yêu thích. Nút phát, tạm dừng, tua và đóng nằm ngay trên dòng của bài đang nghe.
- Nút chèn đặt bài từ giây 0 ở mức 20% và lặp đến hết track video. Nếu bài chưa có trên máy, Cut tải về trước khi chèn. Chọn bài mới sẽ thay phần nhạc nền đang có, và **⌘Z** sẽ khôi phục.
- Kéo đoạn nhạc trên track có biểu tượng nốt nhạc để đổi mốc. Bấm vào đoạn nhạc để mở tab **Audio** và chỉnh âm lượng riêng. Biểu tượng **Play with video** trên dòng đang nghe thử cho phát bài cùng video. Bài chưa chèn chỉ phát thử. Bản xuất MP4 dùng các đoạn nhạc trên timeline.
- Chọn **Import Audio** trong thư viện để dùng MP3, M4A hoặc WAV trên máy. Cut giữ bản sao trong `~/Library/Application Support/Cut/Music` để dùng lại. Các đoạn nhạc đặt theo mốc thời gian của bản dựng và được giới hạn theo độ dài video khi xuất.

Các tệp tải về nằm trong `~/Library/Application Support/Cut/Music/Archive`. Danh mục gồm 42 bản CC0. [Internet Archive](https://archive.org/details/abook-music-freepd-cc0) · [Ghi công từng tệp](https://archive.org/download/abook-music-freepd-cc0/ATTRIBUTION.txt)

Chọn **YouTube Audio Library** trong chỉ mục nhạc, rồi bấm **Open Studio** để tìm và tải bài. Trong Cut, bấm biểu tượng nhập nhạc để chọn một hoặc nhiều tệp đã tải. Cut lưu các tệp này trong `~/Library/Application Support/Cut/Music/YouTube` để tìm, nghe thử, yêu thích và chèn lại. Xem thông tin giấy phép và cách ghi công từng bài trong [hướng dẫn của YouTube](https://support.google.com/youtube/answer/3376882?hl=vi).

Bấm chuột phải vào một bài và chọn **Remove from Library** để bỏ bài khỏi danh sách và chuyển bản lưu trong Cut vào Thùng rác. Bản dựng đang mở dùng bản sao tạm của những bài đã chèn.

## Ghi hình

- Bấm nút ghi hoặc **⌘5** để mở thanh ghi. Cửa sổ Cut ẩn đi trong lúc ghi và hiện lại khi có bản ghi.
- **Screen** ghi cả màn hình, **App** ghi một ứng dụng, **Webcam** ghi webcam, **Both** ghi màn hình kèm webcam.
- Trong **App**, chọn ứng dụng như Zalo hoặc WhatsApp. Kéo trên cửa sổ để chọn vùng, hoặc bấm một lần để ghi cả ứng dụng. Khung ghi bám theo cửa sổ khi cửa sổ di chuyển. Khi ghi cả ứng dụng, cửa sổ cuộc gọi mở sau cũng được ghi.
- **Microphone** ghi tiếng của bạn. **System Audio** ghi mọi âm thanh máy đang phát, gồm tiếng người bên kia, cả khi đeo tai nghe. Tiếng từ ứng dụng khác cũng có trong bản ghi, nên tắt nhạc và thông báo khi cần.
- Mở **Settings** bằng **⌘,** để đổi phím tắt, kích thước tối đa, tốc độ khung hình và cách ghi.

Hãy báo cho người tham gia trước khi ghi cuộc gọi.

## Giọng nói

- Bấm biểu tượng sóng âm hoặc **⌘6** để mở **Voice**. Lần đầu, bấm **Download** để tải bộ đọc giọng (khoảng 3,3 GB, chiếm khoảng 3,8 GB trên máy). Sau đó Cut đọc hoàn toàn trên máy, không gửi giọng hay văn bản đi đâu.
- Bấm **Record** rồi đọc đoạn mẫu, hoặc chọn **Choose File…** để lấy giọng từ tệp âm thanh hay video. Cut dùng tối đa 20 giây, tự chọn đoạn có nhiều lời nhất, giảm tiếng ồn nền rồi ghi lại lời. Sửa những chữ Cut nghe sai, rồi bấm **Save Voice**.
- Dán văn bản rồi bấm **Create Audio** hoặc **⌘↩**. Tệp MP3 hoặc WAV nằm trong `~/Movies/Cut Voice`. Trong lúc đọc, cửa sổ hiện số phần trăm và thời gian còn lại; máy không tự ngủ. Bấm phát để nghe và kéo thanh thời gian để tua, bấm thùng rác để bỏ tệp vào Thùng rác. Khi đang dựng video, bấm dấu cộng để đặt giọng đọc vào chỗ trống gần vạch phát trên track nhạc.
- Trong lúc đọc, Cut cần khoảng 4,5 GB RAM và trả lại ngay khi xong. Máy 8 GB nên đóng bớt ứng dụng nặng.
- Chỉ tạo giọng của chính bạn hoặc của người đã đồng ý.

Bộ đọc dùng [VoxCPM2](https://github.com/OpenBMB/VoxCPM) ([bản 8-bit](https://huggingface.co/mlx-community/VoxCPM2-8bit), giấy phép Apache-2.0) chạy trên GPU của máy bằng [mlx-audio](https://github.com/Blaizzy/mlx-audio). `Resources/Voice/setup.sh` ghim phiên bản và kiểm tra SHA-256 của mọi tệp tải về.

## Podcast

- Trong **Voice**, bấm biểu tượng người đang nói ở một bản đọc. Hoặc bấm **⌘7**, hay thả một tệp âm thanh vào khung xem trước.
- Bấm hoặc thả ảnh vào **Avatar** và **Picture**. Cut tìm khuôn mặt, cắt avatar thành hình tròn ở góc phải dưới và dùng Picture làm nền. Hai ảnh được giữ lại cho lần sau.
- Sóng quanh avatar vẽ từ chính âm thanh: vạch thấp ở dưới là giọng trầm, càng lên trên càng cao. Bấm phát để xem trước.
- Chọn cỡ 16:9 cho YouTube (1920 × 1080, mặc định), 9:16 cho Shorts, TikTok và Reels, 1:1 hoặc 4:5, rồi bấm **Create Video** hoặc **⌘↩** để mở trên timeline.
- Timeline của podcast có thêm track hình nền và track giọng đọc. Bấm track trống để chọn tệp, hoặc thả tệp vào. Bấm biểu tượng cuộn phim hay sóng âm ở đầu track để chọn giọng từ danh sách bản đọc. Bấm một mục rồi nhấn **D** hay **Delete** để xóa. Thay giọng thì sóng và phụ đề được làm lại, còn hình và nhạc giữ nguyên.
- Kéo avatar trong khung xem để đổi chỗ, kéo chấm trắng ở góc để đổi cỡ. Trong tab **Video** có thanh chỉnh cỡ và nút trả về mặc định.
- Tab **Video** có năm mẫu nền: Plain, Studio, Rings, Waves và Paper. Nhập **Episode** và **Title** để đặt chữ vào mẫu; chữ tự nhỏ lại cho vừa. Mẫu đi kèm vị trí avatar cho từng khổ hình. Nếu có hình nền riêng, hình đó thay nền của mẫu.
- Thêm phụ đề, nhạc rồi bấm **Export** để xuất MP4.

## Tiêu chuẩn kiểm thử

- Tạo video podcast từ hai tiếng bíp có mốc biết trước. Vạch sóng trong MP4 phải bật và tắt đúng lúc với âm thanh của MP4, lệch không quá 2 khung hình, kể cả sau khi cắt đoạn đầu.
- Thêm, xóa, hoàn tác và thay hình nền, giọng đọc của podcast, rồi mở lại dự án đã lưu.
- Đổi mẫu nền, chữ, chỗ và cỡ avatar ở bốn khổ hình. Avatar không ra ngoài hình và phụ đề không đè lên avatar ở vị trí của mẫu.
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
