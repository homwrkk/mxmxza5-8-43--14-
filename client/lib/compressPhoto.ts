const MAX_DIMENSION = 2000;
const JPEG_QUALITY = 0.85;

export const compressPhoto = async (photo: File): Promise<File> => {
  const url = URL.createObjectURL(photo);
  try {
    // An <img> applies EXIF orientation when drawn; createImageBitmap options are less widely supported.
    const image = new Image();
    image.src = url;
    await image.decode();

    const scale = Math.min(1, MAX_DIMENSION / Math.max(image.naturalWidth, image.naturalHeight));
    const canvas = document.createElement("canvas");
    canvas.width = Math.round(image.naturalWidth * scale);
    canvas.height = Math.round(image.naturalHeight * scale);
    const context = canvas.getContext("2d");
    if (!context) throw new Error("Canvas is not available");
    context.fillStyle = "#fff";
    context.fillRect(0, 0, canvas.width, canvas.height);
    context.drawImage(image, 0, 0, canvas.width, canvas.height);

    const blob = await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, "image/jpeg", JPEG_QUALITY));
    if (!blob) throw new Error("The photo could not be compressed");
    const takenAt = new Date().toLocaleString("sv-SE").replace(" ", "-").replace(/:/g, "");
    return new File([blob], `photo-${takenAt}.jpg`, { type: "image/jpeg" });
  } finally {
    URL.revokeObjectURL(url);
  }
};
